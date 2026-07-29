/*-------------------------------------------------------------------------*
  1. DATABASE CONNECTIONS (LIBREFS)
  We explicitly label our external payment gateway and internal core bank.
*-------------------------------------------------------------------------*/
/* Web-facing transactional portal holding recent clearing attempts */
libname Pymt_GW ODBC datasrc=PostgreSQL schema=payment_processing;

/* Secure profile initialization for internal core systems */
%include "N:\Profile.sas";
%Profile();
libname Core_Bank ODBC datasrc=&ProdDSN user=&UserID pw=&ProdPW;

/* Establish relative date anchors for rolling windows */
%let yesterday = %eval(%sysfunc(today()) - 1);
%let three_days_ago = %eval(%sysfunc(today()) - 3);


/*-------------------------------------------------------------------------*
  2. TRANSACTION TARGETING & RECONCILIATION
  Isolate E-Check payments cleared yesterday against known master accounts.
*-------------------------------------------------------------------------*/
proc sql;
    create table daily_ach_payments as 
    select 
        account_number,
        payment_order_date,
        payment_method,
        payment_amount,
        routing_number,
        funding_account_number
    from Pymt_GW.ACH_Transactions
    where payment_order_date >= &yesterday
      and payment_order_date ne today()
      and payment_method in ('E-Check','Business E-Check')
      /* Subquery ensures we only evaluate active accounts within our core bank */
      and account_number in (select account_number from Core_Bank.Account_Master);
quit;


/*-------------------------------------------------------------------------*
  3. CREDIT PROFILE SNAPSHOT
  Pull current balances and credit lines for the active transacting cohort.
*-------------------------------------------------------------------------*/
proc sql; 
    create table active_account_balances as 
    select
        account_number,
        current_balance,
        credit_limit
    from Core_Bank.Account_Master
    where account_number in (select account_number from daily_ach_payments);
quit;


/*-------------------------------------------------------------------------*
  4. NACHA HIGH-RISK RETURN ANALYSIS
  Parse corporate dispute codes (R10/R29 = Customer Advised Not Authorized).
  We concatenate routing and account numbers to form a unique banking fingerprint.
*-------------------------------------------------------------------------*/
proc sql;
    create table parsed_nacha_returns as 
    select 
        /* Combine routing number and last 4 of account number to build a matchable string */
        catx('', routing_number, substr(bank_account_number, length(bank_account_number)-3, 4)) as bank_fingerprint
    from Core_Bank.NACHA_Return_Log
    where return_reason_code in ('R10','R29');
quit;

/* Aggregate frequency of returns per banking fingerprint */
proc sql;
    create table return_frequencies as
    select 
        bank_fingerprint,
        count(*) as return_count_total
    from parsed_nacha_returns
    group by bank_fingerprint;
quit;

/* Match current processing accounts back to historical unauthorized return profiles */
proc sql;
    create table matching_payment_profiles as 
    select distinct 
        account_number, 
        catx('', routing_number, funding_account_number) as bank_fingerprint
    from Pymt_GW.ACH_Transactions
    where catx('', routing_number, funding_account_number) in (select bank_fingerprint from parsed_nacha_returns);
quit;

/* Append individual historical risk volumes onto active accounts */
proc sql;
    create table active_nacha_risk_scores as 
    select
        a.account_number,
        b.return_count_total
    from matching_payment_profiles as a 
    left join return_frequencies as b
        on a.bank_fingerprint = b.bank_fingerprint;
quit;

/* Consolidate multi-account exposure to assign a single risk penalty score per account */
proc sql;
    create table account_nacha_summary as
    select 
        account_number,
        sum(return_count_total) as historical_unauth_returns
    from active_nacha_risk_scores
    group by account_number;
quit;


/*-------------------------------------------------------------------------*
  5. TIME-SERIES TRANSACTION VELOCITY AGGREGATIONS
  Calculate rolling 6-Month, 1-Month, and 1-Week activity metrics.
*-------------------------------------------------------------------------*/

/* 6-Month Rolling Velocity Metrics */
proc sql;
    create table velocity_summary_6mos as
    select 
        account_number,
        count(*) as pay_count_6mo,
        sum(payment_amount) as total_paid_6mo format=dollar15.2,
        max(payment_amount) as max_payment_6mo format=dollar15.2,
        /* Tracks velocity of distinct bank routing/account combinations used */
        count(distinct cats(routing_number, '_', funding_account_number)) as unique_banks_6mo
    from Pymt_GW.ACH_Transactions
    where payment_order_date >= today() - 180
    group by account_number;
quit;

/* 1-Month Rolling Velocity Metrics */
proc sql;
    create table velocity_summary_1mo as
    select 
        account_number,
        count(*) as pay_count_1mo,
        sum(payment_amount) as total_paid_1mo format=dollar15.2,
        max(payment_amount) as max_payment_1mo format=dollar15.2,
        count(distinct cats(routing_number, '_', funding_account_number)) as unique_banks_1mo
    from Pymt_GW.ACH_Transactions
    where payment_order_date >= today() - 30
    group by account_number;
quit;

/* 1-Week Rolling Velocity Metrics */
proc sql;
    create table velocity_summary_1wk as
    select 
        account_number,
        count(*) as pay_count_1wk
    from Pymt_GW.ACH_Transactions
    where payment_order_date >= today() - 7
    group by account_number;
quit;


/*-------------------------------------------------------------------------*
  6. NON-SUFFICIENT FUNDS (NSF) HISTORY AGGREGATIONS
  Isolate processing code '272' (Returned Item Fees) across key source systems.
*-------------------------------------------------------------------------*/

/* 1-Month NSF History Extraction */
proc sql;
    create table raw_nsf_1mo as 
    select *
    from Core_Bank.NSF_History
    where transaction_code = '272'
      and substr(reference_number, 13, 2) in ('ZC','QN','AN')
      and reporting_date >= put(intnx('month', today(), -1, 'same'), yymmddn8.)
      and reporting_date <= put(today(), yymmddn8.);
quit;

proc sql;
    create table aggregated_nsf_1mo as
    select 
        account_number,
        count(*) as nsf_count_1mo,
        sum(input(nsf_amount, best32.)) as nsf_dollars_1mo format=dollar15.2
    from raw_nsf_1mo
    group by account_number;
quit;

/* 6-Month NSF History Extraction */
proc sql;
    create table raw_nsf_6mo as 
    select *
    from Core_Bank.NSF_History
    where transaction_code = '272'
      and substr(reference_number, 13, 2) in ('ZC','QN','AN')
      and reporting_date >= put(intnx('month', today(), -6, 'same'), yymmddn8.)
      and reporting_date <= put(today(), yymmddn8.);
quit;

proc sql;
    create table aggregated_nsf_6mo as
    select 
        account_number,
        count(*) as nsf_count_6mo,
        sum(input(nsf_amount, best32.)) as nsf_dollars_6mo format=dollar15.2
    from raw_nsf_6mo
    group by account_number;
quit;


/*-------------------------------------------------------------------------*
  7. RISK SCORING DATA MATRIX (MASTER JOIN)
  Consolidate the transactional, credit, velocity, and default tables.
*-------------------------------------------------------------------------*/
proc sql;
    create table raw_risk_matrix as
    select 
        p.account_number               label='Account Number',
        p.payment_amount               label='Payment Amount',
        
        b.current_balance              label='Current Balance',
        b.credit_limit                 label='Credit Limit',
        
        s1.max_payment_1mo,
        s6.max_payment_6mo,
        
        s1.total_paid_1mo,
        s6.total_paid_6mo,
        
        w1.pay_count_1wk,
        s1.pay_count_1mo,
        s6.pay_count_6mo,
        
        s1.unique_banks_1mo,
        s6.unique_banks_6mo,
        
        r.historical_unauth_returns,
        
        n1.nsf_count_1mo,
        n6.nsf_count_6mo,
        
        n1.nsf_dollars_1mo,
        n6.nsf_dollars_6mo

    from daily_ach_payments as p
    left join active_account_balances as b   on p.account_number = b.account_number
    left join velocity_summary_6mos as s6    on p.account_number = s6.account_number
    left join velocity_summary_1mo as s1     on p.account_number = s1.account_number
    left join velocity_summary_1wk as w1     on p.account_number = w1.account_number
    left join aggregated_nsf_1mo as n1       on p.account_number = n1.account_number
    left join aggregated_nsf_6mo as n6       on p.account_number = n6.account_number
    left join account_nacha_summary as r     on p.account_number = r.account_number
    order by payment_amount desc;
quit;


/*-------------------------------------------------------------------------*
  8. CREDIT RISK RULES ENGINE
  Evaluates behavior flags. Accounts are surfaced if they violate critical 
  thresholds or trigger multiple secondary risk flags (K-out-of-N logic).
*-------------------------------------------------------------------------*/
data screened_risk_accounts;
    set raw_risk_matrix;

    length audit_remarks $500;
    audit_remarks = '';

    condition_count = 0;
    essential_count = 0;

    /* --- Category A: Secondary Behavioral Flags --- */

    if nsf_dollars_6mo >= 2000 then do;
        audit_remarks = catx(', ', audit_remarks, 'High 6Mo NSF Dollars (>= $2k)');
        condition_count + 1;
    end;

    if nsf_count_6mo >= 3 then do;
        audit_remarks = catx(', ', audit_remarks, 'Frequent 6Mo NSF Events (>= 3)');
        condition_count + 1;
    end;

    if unique_banks_6mo >= 3 then do;
        audit_remarks = catx(', ', audit_remarks, 'High Multi-Bank 6Mo Footprint (>= 3)');
        condition_count + 1;
    end;

    if pay_count_6mo > 15 then do;
        audit_remarks = catx(', ', audit_remarks, 'High 6Mo Payment Velocity (> 15)');
        condition_count + 1;
    end;

    if unique_banks_1mo >= 2 then do;
        audit_remarks = catx(', ', audit_remarks, 'Multi-Bank 1Mo Footprint (>= 2)');
        condition_count + 1;
    end;

    if pay_count_1mo >= 4 then do;
        audit_remarks = catx(', ', audit_remarks, 'Elevated 1Mo Payment Velocity (>= 4)');
        condition_count + 1;
    end;

    /* Credit cycling indicator: paying down and re-spending line rapidly */
    if total_paid_1mo > 1.5 * credit_limit then do;
        audit_remarks = catx(', ', audit_remarks, 'Velocity Exceeds 150% of Credit Limit');
        condition_count + 1;
    end;

    /* --- Category B: Essential/Critical Risk Flags --- */

    /* Payment exceeds assigned credit capacity */
    if payment_amount >= credit_limit then do;
        audit_remarks = catx(', ', audit_remarks, 'Single Payment >= Credit Limit');
        condition_count + 1;
        essential_count + 1;
    end;

    /* Absolute large-dollar processing threshold */
    if payment_amount >= 2000 then do;
        audit_remarks = catx(', ', audit_remarks, 'Single Large-Dollar Payment (>= $2k)');
        condition_count + 1;
        essential_count + 1;
    end;

    /* Active recent delinquency indicators */
    if nsf_count_1mo > 0 then do;
        audit_remarks = catx(', ', audit_remarks, 'Active 1Mo NSF Present');
        condition_count + 1;
        essential_count + 1;
    end;

    if unique_banks_1mo >= 3 then do;
        audit_remarks = catx(', ', audit_remarks, 'Critical Multi-Bank 1Mo Footprint (>= 3)');
        condition_count + 1;
        essential_count + 1;
    end;

    if pay_count_1wk >= 3 then do;
        audit_remarks = catx(', ', audit_remarks, 'Extreme 1Wk Velocity Spike (>= 3)');
        condition_count + 1;
        essential_count + 1;
    end;

    /* Prior legal/unauthorized claims filed by account owner */
    if historical_unauth_returns > 0 then do;
        audit_remarks = catx(', ', audit_remarks, 'Prior NACHA R10/R29 Unauth Dispute');
        condition_count + 1;
        essential_count + 1;
    end;

    /* --- Gating Strategy ---
       Route for analyst review if:
       - Triggered at least ONE critical/essential flag, OR
       - Triggered a combination of at least TWO secondary flags.
    */
    if essential_count > 0 or condition_count >= 2;
run;


/*-------------------------------------------------------------------------*
  9. DE-DUPLICATION & PRIORITY SORTING
*-------------------------------------------------------------------------*/
/* Isolate unique accounts from intra-day multi-payment submissions */
proc sort data=screened_risk_accounts out=dedup_accounts nodupkey;
    by account_number;
run;

/* Sort high-exposure accounts to the top of the analyst investigation queue */
proc sort data=dedup_accounts;
    by descending condition_count;
run;


/*-------------------------------------------------------------------------*
  10. DISPOSITION & REPORT DISTRIBUTION
*-------------------------------------------------------------------------*/
proc export 
    data=dedup_accounts
    outfile="n:\pymts_nacha_risk_review"
    label
    dbms=xlsx
    replace;
run;
