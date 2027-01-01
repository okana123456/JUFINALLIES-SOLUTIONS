-- Jufinallies only. Old browser sessions issue independent requests and ignore
-- errors, so rejecting the penalty alone cannot protect the schedule.
begin;
set local lock_timeout='5s';
do $$
begin
  if exists (
    select 1 from unnest(array['loan_penalties','loan_schedules','loan_repayments']) as child(name)
    where not exists (
      select 1 from pg_constraint fk
      join pg_attribute a on a.attrelid=fk.conrelid and a.attname='loan_id'
      where fk.contype='f' and fk.conrelid=to_regclass('public.'||child.name)
        and fk.confrelid='public.loans'::regclass and fk.confdeltype='c'
        and fk.conkey=array[a.attnum] and fk.convalidated
    )
  ) then raise exception 'Missing loan cascade relationship. No changes applied.'; end if;
end $$;

create or replace function public.jufinallies_block_legacy_rollover()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
  if tg_op='DELETE' then
    -- A parent loan deletion cascades after the loan has gone.
    if old.business_id='BIZ-E1D7F7AA' and old.status in ('pending','partial','overdue')
      and exists(select 1 from public.loans l where l.id=old.loan_id
        and l.business_id=old.business_id and l.status='active') then
      raise exception 'Cannot delete an active loan installment. Refresh Jufinallies.';
    end if;
    return old;
  end if;
  if new.business_id <> 'BIZ-E1D7F7AA' then return new; end if;
  if tg_table_name='loan_penalties' then
    if new.reason ilike 'Rollover Penalty (%' then
      raise exception 'Automatic rollover disabled. Refresh Jufinallies.';
    end if;
  elsif tg_table_name='loan_schedules' then
    if new.installment_no>=1000000 and new.interest_due=0
      and new.principal_due=new.total_due and new.total_paid=0
      and new.status='pending' then
      raise exception 'Legacy rollover schedule blocked. Refresh Jufinallies.';
    end if;
  elsif tg_table_name='loans' then
    if old.status='active' and new.maturity_date>old.maturity_date
      and new.total_payable>old.total_payable
      and new.outstanding_balance>old.outstanding_balance
      and new.total_payable-old.total_payable=new.outstanding_balance-old.outstanding_balance
      and new.total_paid=old.total_paid and new.principal_amount=old.principal_amount
      and new.total_interest=old.total_interest and new.term_weeks=old.term_weeks
      and new.weekly_installment=old.weekly_installment then
      raise exception 'Legacy rollover balance change blocked. Refresh Jufinallies.';
    end if;
  end if;
  return new;
end $$;
revoke all on function public.jufinallies_block_legacy_rollover() from public,anon;
drop trigger if exists jf_guard_rollover on public.loan_penalties;
create trigger jf_guard_rollover before insert on public.loan_penalties
for each row execute function public.jufinallies_block_legacy_rollover();
drop trigger if exists jf_guard_rollover on public.loan_schedules;
create trigger jf_guard_rollover before insert or delete on public.loan_schedules
for each row execute function public.jufinallies_block_legacy_rollover();
drop trigger if exists jf_guard_rollover on public.loans;
create trigger jf_guard_rollover before update of maturity_date on public.loans
for each row execute function public.jufinallies_block_legacy_rollover();
select 'Jufinallies rollover protection installed' as status,
  count(*) as enabled_guards
from pg_trigger where tgname='jf_guard_rollover' and tgenabled='O'
  and tgrelid in ('public.loan_penalties'::regclass,'public.loan_schedules'::regclass,'public.loans'::regclass);
commit;
