const events = new Set([
  "home","leads","add","tasks","reports","board","archive","student_profile","excel_export",
]);

export function analyticsPayload(feature) {
  if(typeof feature!=="string" || !events.has(feature)) return null;
  // A fresh random identifier avoids linking activity to students, staff, or browser storage.
  return {
    client_id:crypto.randomUUID(),
    consent:{ad_user_data:"DENIED",ad_personalization:"DENIED"},
    events:[{name:"crm_feature_open",params:{feature}}],
  };
}
