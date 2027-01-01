-- Jufinallies: read-only check of active loans with a prior rollover.
-- Compare original contractual dates, payment history and today's saved schedules.
with candidates as (
  select l.*,c.full_name as client
  from public.loans l
  join public.loan_clients c on c.id=l.client_id and c.business_id=l.business_id
  where l.business_id='BIZ-E1D7F7AA' and l.status='active'
    and exists(select 1 from public.loan_penalties p where p.loan_id=l.id
      and p.business_id=l.business_id and p.reason like 'Rollover Penalty (%')
)
select l.loan_no,l.client,l.disbursement_date,l.first_repayment_date,l.maturity_date,
  l.total_payable,l.total_paid,l.outstanding_balance,l.arrears_amount,l.overdue_days,
  a.events as original_and_changed_terms,p.penalties,s.schedules,r.repayments_total,r.payments
from candidates l
left join lateral (
  select jsonb_agg(jsonb_build_object('action',x.action,'at',x.created_at,
    'old',x.old_value,'new',x.new_value) order by x.created_at) as events
  from public.loan_audit_log x
  where x.business_id=l.business_id and x.record_id=l.id::text
    and x.action in ('loan_disbursed','loan_restructured','loan_edited','loan_updated')
) a on true
left join lateral (
  select jsonb_agg(jsonb_build_object('date',x.date_charged,'reason',x.reason,
    'amount',x.penalty_amount,'waived',x.is_waived) order by x.date_charged) as penalties
  from public.loan_penalties x where x.business_id=l.business_id and x.loan_id=l.id
) p on true
left join lateral (
  select jsonb_agg(jsonb_build_object('no',x.installment_no,'due',x.due_date,
    'amount',x.total_due,'paid',x.total_paid,'status',x.status,'created',x.created_at,
    'principal',x.principal_due,'interest',x.interest_due,'penalty',x.penalty_charged)
    order by x.due_date,x.installment_no) as schedules
  from public.loan_schedules x where x.business_id=l.business_id and x.loan_id=l.id
) s on true
left join lateral (
  select coalesce(sum(x.amount),0) as repayments_total,
    jsonb_agg(jsonb_build_object('date',x.payment_date,'amount',x.amount,
      'principal',x.principal_portion,'interest',x.interest_portion,'penalty',x.penalty_portion)
      order by x.payment_date,x.created_at,x.id) as payments
  from public.loan_repayments x where x.business_id=l.business_id and x.loan_id=l.id
) r on true
order by (l.loan_no='183589') desc,l.loan_no;
