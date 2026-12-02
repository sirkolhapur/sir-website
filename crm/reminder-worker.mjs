export async function processReminders({lease,finish,send,advanceMinutes=15,overdueMinutes=60}) {
  const jobs=await lease({p_advance_minutes:advanceMinutes,p_overdue_minutes:overdueMinutes});
  let sent=0, failed=0;
  for(const job of jobs) {
    let delivered=false;
    try {
      // Use the same key on every delivery attempt, including after a worker crash.
      await send({
        staffId:job.staff_id,
        idempotencyKey:`crm-reminder:${job.task_id}:${job.staff_id}:${job.kind}`,
        notification:{title:"SIR CRM",body:"Open CRM to review your follow-up tasks."},
      });
      delivered=true;
    } catch {
      // Keep provider errors and task details out of notification records.
    }
    if(await finish({p_token:job.lease_token,p_sent:delivered})) {
      if(delivered) sent++; else failed++;
    }
  }
  return {sent,failed};
}
