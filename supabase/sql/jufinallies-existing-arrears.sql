-- Jufinallies only: run in Supabase project iemucoenarynzybowciu.
-- Updates only active loans with incorrect arrears or age. Safe to rerun.
-- No changes to principal, interest, balances, dates, penalties or installments.
begin;
set local lock_timeout = '5s';
set local statement_timeout = '60s';

create temporary table jf_target on commit drop as
select business_id,company_name from public.loan_settings
where lower(regexp_replace(company_name,'[^a-zA-Z0-9]','','g')) in ('jufinallies','jufinalliessolutions');

do $$
begin
  if (select count(*) from jf_target) <> 1 then
    raise exception 'Cannot identify one Jufinallies business. Run SELECT business_id,company_name FROM public.loan_settings; and confirm the correct business before proceeding.';
  end if;
end $$;

create temporary table jf_review on commit drop as
select l.id,l.business_id,l.loan_no,c.full_name as client,l.maturity_date,
       l.total_paid,l.outstanding_balance,l.arrears_amount as old_arrears,
       l.overdue_days as old_days,a.amount as correct_arrears,a.days as correct_days,
       (select al.new_value->>'maturity_date' from public.loan_audit_log al
        where al.business_id=l.business_id and al.record_id=l.id::text
          and al.action='loan_disbursed' order by al.created_at limit 1) as original_maturity,
       exists(select 1 from public.loan_audit_log al where al.business_id=l.business_id
          and al.record_id=l.id::text and al.action in ('loan_restructured','loan_edited')
          and al.new_value ? 'maturity_date') as manual_change,
       (select max(p.date_charged) from public.loan_penalties p
        where p.business_id=l.business_id and p.loan_id=l.id
          and p.reason like 'Rollover Penalty (%') as rollover_date,
       (select count(*) from public.loan_schedules s where s.business_id=l.business_id
          and s.loan_id=l.id and s.status not in ('restructured','cancelled','waived')) as schedule_count
from public.loans l
join jf_target b on b.business_id=l.business_id
left join public.loan_clients c on c.business_id=l.business_id and c.id=l.client_id
cross join lateral public.jufinallies_loan_age(l,(now() at time zone 'Africa/Nairobi')::date) a
where l.status='active';

create temporary table jf_updated on commit drop as
with changed as (
  update public.loans l set arrears_amount=r.correct_arrears,overdue_days=r.correct_days
  from jf_review r
  where l.id=r.id and l.business_id=r.business_id and l.status='active'
    and (l.outstanding_balance,l.total_paid,l.maturity_date,l.arrears_amount,l.overdue_days)
        is not distinct from (r.outstanding_balance,r.total_paid,r.maturity_date,r.old_arrears,r.old_days)
    and (l.arrears_amount,l.overdue_days) is distinct from (r.correct_arrears,r.correct_days)
  returning l.id
)
select id from changed;

do $$
begin
  if exists(select 1 from jf_review r left join jf_updated u on u.id=r.id
    where u.id is null and (r.old_arrears,r.old_days) is distinct from (r.correct_arrears,r.correct_days)) then
    raise exception 'A loan changed during the correction. No changes saved. Run again.';
  end if;
end $$;

select b.business_id,b.company_name,(now() at time zone 'Africa/Nairobi')::date as kenya_date,
       (select count(*) from jf_review) as active_loans_checked,
       (select count(*) from jf_updated) as corrected,
       (select count(*) from jf_review where correct_arrears>0) as loans_in_arrears,
       (select coalesce(sum(correct_arrears),0) from jf_review) as total_arrears,
       (select count(*) from jf_review where rollover_date is not null and not manual_change) as rollover_review_count,
       coalesce((select jsonb_agg(jsonb_build_object(
          'client',r.client,'loan_no',r.loan_no,'original_maturity',r.original_maturity,
          'current_maturity',r.maturity_date,'rollover_date',r.rollover_date,
          'manual_change',r.manual_change,'schedule_count',r.schedule_count,
          'balance',r.outstanding_balance,'old_arrears',r.old_arrears,'new_arrears',r.correct_arrears,
          'old_days',r.old_days,'new_days',r.correct_days,'updated',u.id is not null
       ) order by r.loan_no) from jf_review r left join jf_updated u on u.id=r.id
       where u.id is not null or r.rollover_date is not null or r.schedule_count=0
          or (r.original_maturity is distinct from r.maturity_date::text and r.original_maturity is not null
              and not r.manual_change)),'[]'::jsonb) as affected_accounts
from jf_target b;
commit;
