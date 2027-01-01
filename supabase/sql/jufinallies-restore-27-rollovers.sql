-- JUFINALLIES SOLUTIONS / iemucoenarynzybowciu / BIZ-E1D7F7AA.
-- Preview first. Change false to true only after checking the results.
-- No repayment, penalty record or monetary loan balance is changed.
begin;
set local lock_timeout='5s';
set local statement_timeout='60s';
create temp table jf_mode on commit drop as select false as apply_repair;
create temp table jf_list(loan_no text primary key) on commit drop;
insert into jf_list values
  ('183589'),('010637'),('029152'),('065047'),('076864'),('173904'),('222674'),('371983'),('372791'),('403354'),('422507'),('440672'),('446688'),('448707'),('466470'),('490372'),('496056'),('519740'),('535254'),('827871'),('839751'),('846078'),('933837'),('945941'),('946524'),('954039'),('993196');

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
  if not (select apply_repair from jf_mode) then return; end if;
  insert into public.loan_audit_log(business_id,action,table_name,record_id,old_value,new_value)
  select o.business_id,'jufinallies_rollover_repair','loans',o.id::text,
    jsonb_build_object('loan',to_jsonb(l),'schedules',(select jsonb_agg(to_jsonb(s) order by s.installment_no)
      from public.loan_schedules s where s.loan_id=o.id and s.business_id=o.business_id)),
    jsonb_build_object('loan_no',o.loan_no,'maturity_date',o.original_maturity,
      'balance',o.outstanding_balance,'payment_total',o.total_paid,'booked_extra',o.booked_extra)
  from jf_original o join public.loans l on l.id=o.id;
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
  if exists(select 1 from jf_original o join public.loans l on l.id=o.id
    where l.maturity_date<>o.original_maturity or l.arrears_amount<>o.outstanding_balance
      or l.outstanding_balance<>o.outstanding_balance or l.total_paid<>o.total_paid or l.total_payable<>o.total_payable
      or l.overdue_days<>o.today-(select min(p.due_date) from jf_plan p where p.id=o.id and p.paid<p.total_due)) then
    raise exception 'Final balance or aging validation failed. No changes saved.';
  end if;
end $$;

select case when m.apply_repair then 'RESTORED' else 'PREVIEW ONLY' end as result,
  p.loan_no,p.client,p.shifted_maturity,p.original_maturity,p.total_paid,p.outstanding_balance,
  p.outstanding_balance as arrears,p.today-min(p.due_date) filter(where p.paid<p.total_due) as days_in_arrears,
  p.booked_extra,p.penalty_records
from jf_plan p cross join jf_mode m
group by m.apply_repair,p.loan_no,p.client,p.shifted_maturity,p.original_maturity,p.total_paid,p.outstanding_balance,p.today,p.booked_extra,p.penalty_records
order by (p.loan_no='183589') desc,p.loan_no;
commit;
