-- A contractual due date is payable through the end of that Kenya calendar day.
-- Retain verified legacy rollovers as arrears. Do not change financial amounts or dates.
begin;
set local lock_timeout='5s';
create or replace function public.jufinallies_loan_age(
  p_loan public.loans, p_day date
) returns table(amount numeric, days integer)
language sql stable security invoker set search_path = '' as $$
  with rollover as (
    select max(p.date_charged) as rollover_date
    from public.loan_penalties p
    where p.business_id=p_loan.business_id and p.loan_id=p_loan.id
      and p.reason like 'Rollover Penalty (%' and p.date_charged<=p_day
      and (select array_agg(s.due_date-p.date_charged order by s.due_date)
           from public.loan_schedules s where s.loan_id=p_loan.id
             and s.business_id=p_loan.business_id and s.installment_no>=1000000
             and s.status not in ('restructured','cancelled','waived'))=array[7,14,21]
  ), schedule_totals as (
    select count(*) as rows_seen,
      coalesce(sum(s.total_due-s.total_paid) filter(where s.total_due>s.total_paid and
        s.due_date<p_day),0) as missed,
      min(s.due_date) filter(where s.total_due>s.total_paid and s.due_date<p_day) as oldest
    from public.loan_schedules s
    where s.business_id=p_loan.business_id and s.loan_id=p_loan.id
      and s.status not in ('restructured','cancelled','waived')
  ), amounts as (
    select case
      when p_loan.status<>'active' or p_loan.outstanding_balance<=0 then 0
      when rollover_date is not null or p_loan.maturity_date<p_day then p_loan.outstanding_balance
      when rows_seen=0 and p_loan.maturity_date=p_day and p_loan.overdue_days=0 then 0
      when rows_seen=0 then least(p_loan.outstanding_balance,greatest(0,p_loan.arrears_amount))
      else least(p_loan.outstanding_balance,missed) end as amount,
      case when rollover_date is not null then least(rollover_date,oldest)
           when p_loan.maturity_date<p_day then least(p_loan.maturity_date,oldest)
           else oldest end as oldest
    from schedule_totals cross join rollover
  )
  select amount,case when amount<=0 then 0
    else greatest(0,coalesce(p_day-oldest,p_loan.overdue_days)) end from amounts;
$$;

revoke all on function public.jufinallies_loan_age(public.loans,date) from public,anon;
grant execute on function public.jufinallies_loan_age(public.loans,date) to authenticated,service_role;

-- One-time catch-up, limited to the verified Jufinallies business.
-- The existing payment trigger and staff refresh both call the revised function.
create temp table jf_due_day on commit drop as
select l.id,l.business_id,l.loan_no,l.maturity_date,l.total_paid,l.outstanding_balance,
  l.arrears_amount as old_arrears,l.overdue_days as old_days,
  a.amount as new_arrears,a.days as new_days
from public.loans l
cross join lateral public.jufinallies_loan_age(l,(now() at time zone 'Africa/Nairobi')::date) a
where l.business_id='BIZ-E1D7F7AA' and l.status='active'
  and (l.arrears_amount,l.overdue_days) is distinct from (a.amount,a.days)
for update of l;

update public.loans l set arrears_amount=d.new_arrears,overdue_days=d.new_days
from jf_due_day d where l.id=d.id and l.business_id=d.business_id
  and (l.total_paid,l.outstanding_balance,l.maturity_date,l.arrears_amount,l.overdue_days)
      is not distinct from (d.total_paid,d.outstanding_balance,d.maturity_date,d.old_arrears,d.old_days);

-- A payment made on the last day may have been labelled overdue by the old UI.
update public.loan_schedules s set status=case when s.total_paid>0 then 'partial' else 'pending' end
from public.loans l
where l.business_id='BIZ-E1D7F7AA' and l.status='active' and l.outstanding_balance>0
  and l.id=s.loan_id and s.business_id=l.business_id and s.status='overdue'
  and s.due_date=(now() at time zone 'Africa/Nairobi')::date
  and s.total_paid<s.total_due and (l.maturity_date is null or l.maturity_date>=s.due_date)
  and s.installment_no<1000000;
notify pgrst,'reload schema';
select 'Jufinallies due-day cutoff ready' as status,
  (now() at time zone 'Africa/Nairobi')::date as kenya_date,
  count(*) as updated_loans,
  count(*) filter(where old_arrears>0 and new_arrears=0) as removed_from_arrears,
  count(*) filter(where old_arrears>new_arrears and new_arrears>0) as earlier_arrears_retained
from jf_due_day;
commit;
