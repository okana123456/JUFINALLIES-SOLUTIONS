-- JUFINALLIES SOLUTIONS / iemucoenarynzybowciu / BIZ-E1D7F7AA.
-- One execution. Confirm a backup and pause payments for these accounts first.
-- Retains all repayments, contractual principal, interest and outstanding balances.
-- Duplicate penalty records are marked waived only if the booked difference
-- proves the duplicate was not included in the loan balance.
begin;
set local lock_timeout='5s';
set local statement_timeout='60s';
create temp table jf_list(loan_no text primary key, paid numeric, balance numeric, maturity date) on commit drop;
insert into jf_list values
  ('183589',8500.00,4016.25,'2027-01-18'),
  ('010637',8345.00,1737.75,'2027-01-17'),
  ('029152',11070.00,6.50,'2026-12-20'),
  ('065047',6000.00,550.00,'2027-01-04'),
  ('076864',3590.00,5680.50,'2026-12-18'),
  ('173904',5400.00,1155.00,'2027-01-15'),
  ('222674',8680.00,1416.00,'2027-01-01'),
  ('371983',9005.00,2.25,'2027-01-10'),
  ('372791',8000.00,2350.00,'2026-10-17'),
  ('403354',10770.00,300.83,'2027-01-01'),
  ('422507',1100.00,5670.00,'2026-12-20'),
  ('440672',3250.00,3412.50,'2027-01-15'),
  ('446688',6040.00,4158.00,'2027-01-09'),
  ('448707',6495.00,5.25,'2027-01-14'),
  ('466470',7680.00,2557.80,'2027-01-18'),
  ('490372',9000.00,1050.00,'2026-12-05'),
  ('496056',5150.00,4042.50,'2026-12-06'),
  ('519740',7380.00,2925.30,'2027-01-18'),
  ('535254',1670.00,8746.50,'2026-11-13'),
  ('827871',9000.00,150.00,'2026-12-21'),
  ('839751',4950.00,4776.59,'2027-01-19'),
  ('846078',2500.00,7166.25,'2027-01-18'),
  ('933837',7500.00,1575.00,'2027-01-15'),
  ('945941',3340.00,7342.65,'2027-01-18'),
  ('946524',10400.00,5733.00,'2027-01-19'),
  ('954039',5370.00,1186.50,'2027-01-09'),
  ('993196',8680.00,4762.80,'2027-01-01');

create temp table jf_original on commit drop as
select l.id,l.business_id,l.loan_no,c.full_name as client,l.total_paid,l.total_payable,
  l.outstanding_balance,l.maturity_date as shifted_maturity,
  (x.new_value->>'maturity_date')::date as original_maturity,
  (x.new_value->>'first_repayment_date')::date as first_due,
  (x.new_value->>'term_weeks')::int as weeks,
  (x.new_value->>'weekly_installment')::numeric as weekly,
  (x.new_value->>'principal_amount')::numeric as principal,
  (x.new_value->>'total_interest')::numeric as interest,
  (x.new_value->>'total_payable')::numeric as original_total,
  l.total_payable-(x.new_value->>'total_payable')::numeric as booked_extra,
  (now() at time zone 'Africa/Nairobi')::date as today,
  (select sum(r.amount) from public.loan_repayments r where r.business_id=l.business_id and r.loan_id=l.id) as receipts,
  (select sum(p.penalty_amount) from public.loan_penalties p where p.business_id=l.business_id and p.loan_id=l.id
     and p.reason like 'Rollover Penalty (%' and not p.is_waived) as penalty_records
from jf_list t join public.loans l on l.loan_no=t.loan_no and l.business_id='BIZ-E1D7F7AA'
join public.loan_clients c on c.id=l.client_id and c.business_id=l.business_id
join public.loan_audit_log x on x.business_id=l.business_id and x.record_id=l.id::text and x.action='loan_disbursed'
where l.status='active' and l.outstanding_balance>0
  and (l.total_paid,l.outstanding_balance,l.maturity_date)=(t.paid,t.balance,t.maturity)
  and x.new_value->>'loan_no'=l.loan_no and x.new_value->>'interest_type'='flat'
  and l.principal_amount=(x.new_value->>'principal_amount')::numeric
  and l.total_interest=(x.new_value->>'total_interest')::numeric
  and l.first_repayment_date=(x.new_value->>'first_repayment_date')::date
  and l.term_weeks=(x.new_value->>'term_weeks')::int
  and l.weekly_installment=(x.new_value->>'weekly_installment')::numeric
  and not exists(select 1 from public.loan_audit_log e where e.business_id=l.business_id and e.record_id=l.id::text
    and e.action in ('loan_edited','loan_restructured','loan_updated','jufinallies_rollover_repair'))
  and exists(select 1 from public.loan_schedules s where s.business_id=l.business_id and s.loan_id=l.id
    and s.installment_no>=1000000 and s.status in ('pending','partial','overdue','paid'))
  and exists(select 1 from public.loan_penalties p where p.business_id=l.business_id and p.loan_id=l.id
    and p.reason like 'Rollover Penalty (%' and p.date_charged+21=l.maturity_date)
for update of l;

do $$
begin
  if (select count(*) from jf_original)<>27 or (select count(distinct id) from jf_original)<>27 then
    raise exception 'The 27 audited rollover loans no longer match. No changes saved.';
  end if;
  if exists(select 1 from jf_original where original_maturity is null or original_maturity>=shifted_maturity
    or original_maturity>today or weeks not in (4,6) or original_maturity<>first_due+7*(weeks-1)
    or original_total<>principal+interest or booked_extra<0 or booked_extra>coalesce(penalty_records,0)
    or receipts is distinct from total_paid or total_paid+outstanding_balance<>total_payable) then
    raise exception 'A balance, loan term, or penalty amount could not be verified. No changes saved.';
  end if;
end $$;

-- Retain one entry per exact charge. Never deduct it from a balance twice.
create temp table jf_duplicates on commit drop as
select id,loan_id,penalty_amount from (
  select p.id,p.loan_id,p.penalty_amount,
    row_number() over(partition by p.loan_id,p.date_charged,p.reason,p.penalty_amount
      order by p.created_at,p.id) as position
  from public.loan_penalties p join jf_original o on o.id=p.loan_id and o.business_id=p.business_id
  where p.reason like 'Rollover Penalty (%' and not p.is_waived
) ranked where position>1;

do $$
begin
  if (select count(*) from jf_duplicates)<>16 or (select count(distinct loan_id) from jf_duplicates)<>15
    or (select sum(penalty_amount) from jf_duplicates)<>2328.99
    or exists(select 1 from jf_original o where o.booked_extra<>o.penalty_records-
      coalesce((select sum(d.penalty_amount) from jf_duplicates d where d.loan_id=o.id),0)) then
    raise exception 'Penalty records do not reconcile with the booked loan totals. No changes saved.';
  end if;
end $$;

-- Keep the original paid rows. Rebuild only the missing weekly installments.
-- The already-booked difference belongs on the final installment, not in principal.
create temp table jf_plan on commit drop as
with parts as (
  select o.*,n as installment_no,first_due+(n-1)*7 as due_date,
    case when n=weeks then principal-round(principal/weeks,2)*(weeks-1)
      else round(principal/weeks,2) end as principal_due,
    case when n=weeks then interest-round(interest/weeks,2)*(weeks-1)
      else round(interest/weeks,2) end as interest_due,
    case when n=weeks then booked_extra else 0 end as penalty_charged,
    case when n=weeks then total_payable-weekly*(weeks-1) else weekly end as total_due,
    greatest(0,total_paid-weekly*(n-1)) as available
  from jf_original o cross join lateral generate_series(1,o.weeks) n
)
select p.*,least(p.total_due,p.available) as paid,
  (select min(r.payment_date) from (
    select r.payment_date,sum(r.amount) over(order by r.payment_date,r.created_at,r.id) as running
    from public.loan_repayments r where r.business_id=p.business_id and r.loan_id=p.id
  ) r where r.running>=p.weekly*(p.installment_no-1)+p.total_due) as paid_at
from parts p;

do $$
begin
  if exists(select 1 from jf_plan p join public.loan_schedules s
      on s.loan_id=p.id and s.installment_no=p.installment_no
      where s.business_id<>p.business_id or s.status<>'paid' or s.due_date<>p.due_date
        or s.total_due<>p.total_due or s.total_paid<>p.paid or s.total_paid<>s.total_due)
    or exists(select 1 from jf_original o join public.loan_schedules s on s.loan_id=o.id
        where s.installment_no<1000000 and (s.installment_no<1 or s.installment_no>o.weeks))
    or exists(select 1 from jf_plan group by id having sum(total_due)<>max(total_payable)
        or sum(paid)<>max(total_paid) or sum(total_due-paid)<>max(outstanding_balance)
        or sum(principal_due)<>max(principal) or sum(interest_due)<>max(interest)) then
    raise exception 'A surviving original installment or payment allocation does not match. No changes saved.';
  end if;
end $$;

do $$
begin

  insert into public.loan_audit_log(business_id,action,table_name,record_id,old_value,new_value)
  select o.business_id,'jufinallies_rollover_repair','loans',o.id::text,
    jsonb_build_object('loan',to_jsonb(l),'penalties',(select jsonb_agg(to_jsonb(p) order by p.created_at,p.id)
      from public.loan_penalties p where p.loan_id=o.id and p.business_id=o.business_id),
      'schedules',(select jsonb_agg(to_jsonb(s) order by s.installment_no)
      from public.loan_schedules s where s.loan_id=o.id and s.business_id=o.business_id)),
    jsonb_build_object('loan_no',o.loan_no,'maturity_date',o.original_maturity,
      'balance',o.outstanding_balance,'payment_total',o.total_paid,'booked_extra',o.booked_extra)
  from jf_original o join public.loans l on l.id=o.id;
  update public.loan_penalties p set is_waived=true,waived_at=now(),
    waived_reason='Duplicate rollover record only; original charge retained, balance unchanged'
  from jf_duplicates d where p.id=d.id and p.business_id='BIZ-E1D7F7AA' and not p.is_waived;
  if not found or (select count(*) from public.loan_penalties p join jf_duplicates d on d.id=p.id
    where p.is_waived and p.waived_reason='Duplicate rollover record only; original charge retained, balance unchanged')<>16 then
    raise exception 'Duplicate record check failed. No changes saved.';
  end if;
  update public.loan_schedules s set status='restructured'
  from jf_original o where s.loan_id=o.id and s.business_id=o.business_id
    and s.installment_no>=1000000 and s.status in ('pending','partial','overdue','paid');
  insert into public.loan_schedules(business_id,loan_id,installment_no,due_date,principal_due,interest_due,
    penalty_charged,total_due,principal_paid,interest_paid,total_paid,status,paid_at)
  select p.business_id,p.id,p.installment_no,p.due_date,p.principal_due,p.interest_due,p.penalty_charged,p.total_due,
    least(p.principal_due,round(least(p.paid,p.total_due-p.penalty_charged)*p.principal_due/
      nullif(p.principal_due+p.interest_due,0),2)),
    least(p.interest_due,round(least(p.paid,p.total_due-p.penalty_charged)*p.interest_due/
      nullif(p.principal_due+p.interest_due,0),2)),
    p.paid,case when p.paid=p.total_due then 'paid' else 'overdue' end,
    case when p.paid=p.total_due then p.paid_at end
  from jf_plan p where not exists(select 1 from public.loan_schedules s where s.loan_id=p.id and s.installment_no=p.installment_no);
  update public.loans l set maturity_date=o.original_maturity
  from jf_original o where l.id=o.id and l.business_id=o.business_id;
  if exists(select 1 from jf_original o where o.booked_extra is distinct from
      (select sum(p.penalty_amount) from public.loan_penalties p where p.business_id=o.business_id and p.loan_id=o.id
        and p.reason like 'Rollover Penalty (%' and not p.is_waived)) then
    raise exception 'Final penalty reconciliation failed. No changes saved.';
  end if;
  if exists(select 1 from jf_original o join public.loans l on l.id=o.id
    where l.maturity_date<>o.original_maturity or l.arrears_amount<>o.outstanding_balance
      or l.outstanding_balance<>o.outstanding_balance or l.total_paid<>o.total_paid or l.total_payable<>o.total_payable
      or l.overdue_days<>o.today-(select min(p.due_date) from jf_plan p where p.id=o.id and p.paid<p.total_due)) then
    raise exception 'Final balance or aging validation failed. No changes saved.';
  end if;
end $$;

select 'RESTORED' as result,
  p.loan_no,p.client,p.shifted_maturity,p.original_maturity,p.total_paid,p.outstanding_balance,
  p.outstanding_balance as arrears,p.today-min(p.due_date) filter(where p.paid<p.total_due) as days_in_arrears,
  p.booked_extra,(select count(*) from jf_duplicates d where d.loan_id=p.id) as duplicates_marked,
  (select count(*) from jf_original) as loans_restored,
  (select count(*) from jf_duplicates) as duplicate_records_marked,
  (select sum(outstanding_balance) from jf_original) as restored_arrears
from jf_plan p
group by p.id,p.loan_no,p.client,p.shifted_maturity,p.original_maturity,p.total_paid,p.outstanding_balance,p.today,p.booked_extra,p.penalty_records
order by (p.loan_no='183589') desc,p.loan_no;
commit;
