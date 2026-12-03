import {validateRows} from "./sir-crm-import.mjs";
export function validateAdminLeads(rows) {
  const header=(rows[0]||[]).map(v=>String(v??"").trim().toLowerCase());
  const names=["student name","school name","student contact"];
  if(names.some(n=>header.filter(v=>v===n).length!==1))throw Error("Use the three required column headings in the sample.");
  const cols=names.map(n=>header.indexOf(n));
  const mapped=[["Student Name","School","Mobile Number"],...rows.slice(1).map(r=>cols.map(i=>r[i]))];
  const checked=validateRows(mapped);
  for(const entry of checked){
    if(entry.status==="valid" && (!entry.row.school_name || entry.row.school_name.length>200)){entry.status="invalid";entry.detail="School name required (up to 200 characters).";}
    if(entry.status==="valid" && !/^[6-9][0-9]{9}$/.test(entry.row.phone)){entry.status="invalid";entry.detail="Enter a valid Indian mobile number.";}
    entry.row.source="other";
  }
  return checked;
}
