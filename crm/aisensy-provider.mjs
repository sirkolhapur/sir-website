// AiSensy API campaign transport. No credentials or campaign names in source.
// HTTP 200 confirms request acceptance only, not WhatsApp delivery.
export function createAiSensyProvider({apiKey,campaigns,transport=fetch}) {
  if(typeof apiKey!=="string" || !apiKey.trim() || !campaigns || typeof campaigns!=="object")
    throw new Error("AiSensy provider configuration is incomplete.");
  return {
    async sendTemplate(job) {
      const key=job.template_name+":"+job.language;
      const campaign=Object.hasOwn(campaigns,key)?campaigns[key]:null;
      const params=job.templateParams ?? [];
      if(!campaign || typeof campaign.name!=="string" || !campaign.name.trim() ||
          !Number.isInteger(campaign.paramCount) || campaign.paramCount<0 ||
          !Array.isArray(params) || params.length!==campaign.paramCount || params.some(p=>typeof p!=="string") ||
          !/^91[6-9]\d{9}$/.test(job.to || "") ||
          typeof job.userName!=="string" || !job.userName.trim()){
        const error=new Error("Invalid or unmapped AiSensy campaign request.");
        error.retryable=false;
        throw error;
      }
      const response=await transport("https://backend.aisensy.com/campaign/t1/api/v2",{
        method:"POST",headers:{"Content-Type":"application/json"},
        body:JSON.stringify({apiKey,campaignName:campaign.name,destination:"+"+job.to,
          userName:job.userName,templateParams:params,source:"SIR CRM"}),
        signal:AbortSignal.timeout(10000),
      });
      if(response.status!==200){
        const error=new Error("AiSensy request not confirmed.");
        // A timeout or server error could occur after acceptance; do not blindly resend.
        if(response.status===429) error.retryable=true;
        else if(response.status>=400 && response.status<500) error.retryable=false;
        throw error;
      }
      // Public campaign documentation does not guarantee a correlatable message ID.
      // Do not fabricate a Meta message ID or mark the message delivered.
      return {accepted:true,messageId:null};
    },
  };
}
