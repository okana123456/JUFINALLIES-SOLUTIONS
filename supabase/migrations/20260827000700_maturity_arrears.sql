-- Jufinallies: arrears are a classification, not a new disbursement.
-- This migration does not create penalties, move dates or modify repayments.
begin;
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
        (s.due_date<p_day or (s.due_date=p_day and p_loan.maturity_date<=p_day))),0) as missed,
      min(s.due_date) filter(where s.total_due>s.total_paid and s.due_date<=p_day) as oldest
    from public.loan_schedules s
    where s.business_id=p_loan.business_id and s.loan_id=p_loan.id
      and s.status not in ('restructured','cancelled','waived')
  ), amounts as (
    select case
      when p_loan.status<>'active' or p_loan.outstanding_balance<=0 then 0
      when rollover_date is not null or p_loan.maturity_date<=p_day then p_loan.outstanding_balance
      when rows_seen=0 then least(p_loan.outstanding_balance,greatest(0,p_loan.arrears_amount))
      else least(p_loan.outstanding_balance,missed) end as amount,
      case when rollover_date is not null then least(rollover_date,oldest)
           when p_loan.maturity_date<=p_day then least(p_loan.maturity_date,oldest)
           else oldest end as oldest
    from schedule_totals cross join rollover
  )
  select amount,case when amount<=0 then 0
    else greatest(0,coalesce(p_day-oldest,p_loan.overdue_days)) end from amounts;
$$;

-- All payment paths, including C2B and wallet transfers, update the loan after
-- applying the payment. Recalculate using the new balance and current schedule.
create or replace function public.jufinallies_age_on_payment()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  select a.amount,a.days into new.arrears_amount,new.overdue_days
  from public.jufinallies_loan_age(new,(now() at time zone 'Africa/Nairobi')::date) a;
  return new;
end;
$$;
drop trigger if exists jufinallies_age_on_payment on public.loans;
create trigger jufinallies_age_on_payment
before update of outstanding_balance,total_paid,status,maturity_date on public.loans
for each row execute function public.jufinallies_age_on_payment();

create or replace function public.jufinallies_refresh_aging(p_business_id text)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare
  day_today date := (now() at time zone 'Africa/Nairobi')::date;
  changed integer;
  actor_id uuid;
  can_manage boolean;
begin
  select s.id,regexp_split_to_array(lower(s.role),'\s*,\s*') && array['admin','branch_manager']
    into actor_id,can_manage from public.loan_staff s
  where s.auth_user_id=auth.uid() and s.is_active and s.business_id=p_business_id;
  if actor_id is null or p_business_id is distinct from public.current_jufinallies_business_id() then
    raise exception 'No active staff access to this business' using errcode='42501';
  end if;
  with calculated as (
    select l.id,a.amount,a.days,l.outstanding_balance,l.total_paid,l.maturity_date from public.loans l
    cross join lateral public.jufinallies_loan_age(l,day_today) a
    where l.business_id=p_business_id and l.status='active'
      and (can_manage or l.loan_officer_id=actor_id)
  )
  update public.loans l set arrears_amount=c.amount,overdue_days=c.days
  from calculated c where l.business_id=p_business_id and l.id=c.id and l.status='active'
    and (l.outstanding_balance,l.total_paid,l.maturity_date) is not distinct from (c.outstanding_balance,c.total_paid,c.maturity_date)
    and (l.arrears_amount,l.overdue_days) is distinct from (c.amount,c.days);
  get diagnostics changed=row_count;
  return jsonb_build_object('as_of',day_today,'updated',changed);
end;
$$;
revoke all on function public.jufinallies_loan_age(public.loans,date) from public,anon;
revoke all on function public.jufinallies_age_on_payment() from public,anon;
revoke all on function public.jufinallies_refresh_aging(text) from public,anon;
grant execute on function public.jufinallies_loan_age(public.loans,date) to authenticated,service_role;
grant execute on function public.jufinallies_refresh_aging(text) to authenticated;
notify pgrst,'reload schema';
commit;
select 'Jufinallies maturity arrears ready' as status;
