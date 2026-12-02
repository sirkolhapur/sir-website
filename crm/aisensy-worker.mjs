// Shared queue runner for AiSensy. Do not switch providers while jobs are pending.
export function prepareAiSensyJob(job,campaigns) {
  const key=job.template_name+":"+job.language;
  const campaign=Object.hasOwn(campaigns,key)?campaigns[key]:null;
  const fields={student_name:job.student_name,parent_name:job.parent_name,course_interest:job.course_interest};
  if(!campaign || !Array.isArray(campaign.fields) || campaign.fields.length!==campaign.paramCount ||
      campaign.fields.some(field=>!Object.hasOwn(fields,field)||typeof fields[field]!=="string"||!fields[field].trim()) ||
      typeof job.student_name!=="string"||!job.student_name.trim()){
    const error=new Error("Campaign mapping or recipient data incomplete.");
    error.retryable=false;
    throw error;
  }
  return {...job,userName:job.student_name,templateParams:campaign.fields.map(field=>fields[field])};
}
export async function runAiSensyQueue({rpc,provider,campaigns,now=Date.now}) {
  const jobs=await rpc("crm_lease_aisensy_messages",{});
  for(const job of jobs) {
    let outcome="unknown";
    try {
      if(job.template_name==="sir_sage_scholarship_invite" && now()>=Date.parse("2026-12-20T11:00:00+05:30")){
        // Terminal failure: no transport call, no automatic retry.
        outcome="failed";
      } else {
        const receipt=await provider.sendTemplate(prepareAiSensyJob(job,campaigns));
        if(receipt?.accepted===true) outcome="accepted";
      }
    } catch(error) {
      if(error instanceof Error && typeof error.retryable==="boolean") outcome=error.retryable?"retry":"failed";
    }
    // No provider ID is guaranteed by the campaign endpoint. Acceptance is not delivery.
    await rpc("crm_finish_aisensy_message",{p_token:job.lease_token,p_outcome:outcome});
  }
  return {processed:jobs.length};
}
