export const columns = [
  ["Student Name","student_name"],["Mobile Number","phone"],["Parent Name","parent_name"],
  ["Alternate Mobile","alternate_mobile"],["Class","student_class"],["School","school_name"],
  ["Tehsil","tehsil"],["Village/City","village_city"],["Course","course_interest"],
  ["Email","email"],["Source","source"],["Priority","priority"],
  ["Conversation Notes","note"],["Next Follow-up","next_follow_up_at"],
];

export function parseCsv(text) {
  const records = [];
  let row = [], value = "", quoted = false, closed = false;
  text = text.replace(/^\uFEFF/, "");
  for (let i = 0; i < text.length; i++) {
    const character = text[i];
    if (quoted) {
      if (character !== '"') value += character;
      else if (text[i + 1] === '"') { value += '"'; i++; }
      else { quoted = false; closed = true; }
    } else if (character === "," || character === "\n" || character === "\r") {
      row.push(value); value = ""; closed = false;
      if (character !== ",") {
        if (character === "\r" && text[i + 1] === "\n") i++;
        records.push(row); row = [];
      }
    } else if (character === '"' && !value && !closed) quoted = true;
    else if (character === '"' || closed) throw new Error("Invalid CSV quoting.");
    else value += character;
  }
  if (quoted) throw new Error("CSV has an unclosed quoted cell.");
  if (row.length || value || closed) records.push([...row,value]);
  return records;
}

const mobile = (value) => {
  const digits = String(value || "").replace(/\D/g,"");
  if (digits.length === 10) return digits;
  if (/^(91\d{10}|0\d{10})$/.test(digits)) return digits.slice(-10);
  return "";
};

export function validateRows([header,...table]) {
  if (!header) throw new Error("The file is empty.");
  if (table.length > 5000) throw new Error("Upload no more than 5,000 rows per file.");
  const keys = header.map((value) => columns.find(([label]) => label.toLowerCase() === String(value).trim().toLowerCase())?.[1]);
  if (!keys.includes("student_name") || !keys.includes("phone")) throw new Error("Include Student Name and Mobile Number headers.");
  const identities = new Set();
  return table.flatMap((cells,index) => {
    if (!cells.some((value) => String(value ?? "").trim())) return [];
    const row = {row_number:index+1};
    keys.forEach((key,i) => { if(key) row[key]=String(cells[i] ?? "").trim(); });
    const errors = [];
    if (!row.student_name || row.student_name.length>120) errors.push("Enter a student name of up to 120 characters.");
    row.phone=mobile(row.phone);
    if (!row.phone) errors.push("Enter a valid mobile.");
    if (row.alternate_mobile && !mobile(row.alternate_mobile)) errors.push("Enter a valid alternate mobile.");
    if (row.next_follow_up_at) {
      const timestamp = Date.parse(row.next_follow_up_at.replace(" ","T") + "+05:30");
      if (!/^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}$/.test(row.next_follow_up_at) || !Number.isFinite(timestamp)) errors.push("Use YYYY-MM-DD HH:MM for follow-up.");
      else row.next_follow_up_at = new Date(timestamp).toISOString();
    }
    const identity = row.phone + "|" + (row.student_name || "").toLowerCase().replace(/\s+/g," ");
    let status = errors.length ? "invalid" : "valid";
    if (!errors.length && identities.has(identity)) { status = "duplicate"; errors.push("Matches another row in the file."); }
    if (status==="valid") identities.add(identity);
    return [{row,status,detail:errors.join(" ")}];
  });
}

export async function parseXlsx(file) {
  const buffer = await file.arrayBuffer();
  const view = new DataView(buffer);
  const bytes = new Uint8Array(buffer);
  const decode = new TextDecoder();
  let end = bytes.length - 22;
  for (; end >= Math.max(0, bytes.length-65557); end--) {
    if (view.getUint32(end,true)===0x06054b50 && end+22+view.getUint16(end+20,true)===bytes.length) break;
  }
  if (end < Math.max(0, bytes.length-65557)) throw new Error("Invalid XLSX archive.");
  const count = view.getUint16(end+10,true);
  if (count>500 || view.getUint16(end+4,true)!==0 || view.getUint16(end+6,true)!==0) throw new Error("Unsupported XLSX archive.");
  const entries = new Map();
  let offset = view.getUint32(end+16,true);
  for (let i=0; i<count; i++) {
    if (offset+46>end || view.getUint32(offset,true)!==0x02014b50) throw new Error("Invalid XLSX directory.");
    const nameLength = view.getUint16(offset+28,true);
    const name = decode.decode(bytes.subarray(offset+46,offset+46+nameLength));
    entries.set(name,{method:view.getUint16(offset+10,true), compressed:view.getUint32(offset+20,true), size:view.getUint32(offset+24,true), start:view.getUint32(offset+42,true)});
    offset+=46+nameLength+view.getUint16(offset+30,true)+view.getUint16(offset+32,true);
  }
  async function xml(name) {
    const entry = entries.get(name);
    if (!entry) return null;
    const {method,compressed,size,start} = entry;
    const max = 8*1024*1024;
    if (size>max || start+30>end || view.getUint32(start,true)!==0x04034b50 || ![0,8].includes(method)) throw new Error("Unsupported XLSX entry.");
    const first = start+30+view.getUint16(start+26,true)+view.getUint16(start+28,true);
    if (first+compressed>end) throw new Error("Invalid XLSX entry.");
    const blob = new Blob([bytes.subarray(first,first+compressed)]);
    const stream = method===8 ? blob.stream().pipeThrough(new DecompressionStream("deflate-raw")) : blob.stream();
    const reader = stream.getReader();
    let total=0, contents="";
    const decoder = new TextDecoder();
    for (;;) {
      const {value,done}=await reader.read();
      if(done) break;
      total+=value.length;
      if (total>max || total>size) { await reader.cancel(); throw new Error("XLSX entry exceeds its declared size."); }
      contents+=decoder.decode(value,{stream:true});
    }
    if (total!==size) throw new Error("Incomplete XLSX entry.");
    contents+=decoder.decode();
    if (/<!DOCTYPE/i.test(contents)) throw new Error("Unsupported XLSX document.");
    const document = new DOMParser().parseFromString(contents,"application/xml");
    if (document.getElementsByTagName("parsererror").length) throw new Error("Invalid XLSX document.");
    return document;
  }
  const workbook=await xml("xl/workbook.xml");
  const relationships=await xml("xl/_rels/workbook.xml.rels");
  const sheets=[...(workbook?.getElementsByTagNameNS("*","sheet") || [])];
  const sheet=sheets.find((node)=>node.getAttribute("name")==="Sample Data") || sheets.find((node)=>node.getAttribute("name")!=="Instructions");
  const id=sheet?.getAttributeNS("http://schemas.openxmlformats.org/officeDocument/2006/relationships","id");
  const relationship=[...(relationships?.getElementsByTagNameNS("*","Relationship") || [])].find((node)=>node.getAttribute("Id")===id);
  const target=relationship?.getAttribute("Target");
  const path=target?.startsWith("/") ? target.slice(1) : "xl/"+target;
  if (!/^xl\/worksheets\/[\w.-]+\.xml$/.test(path)) throw new Error("No supported data worksheet found.");
  const document=await xml(path);
  const strings=await xml("xl/sharedStrings.xml");
  const text=(parent)=>[...parent.getElementsByTagNameNS("*","t")].map(node=>node.textContent).join("");
  const shared=[...(strings?.getElementsByTagNameNS("*","si") || [])].map(text);
  const rows=[...(document?.getElementsByTagNameNS("*","row") || [])];
  if (rows.length>5001) throw new Error("Upload no more than 5,000 rows per file.");
  return rows.map((row)=>{
    const values=[];
    for (const cell of row.getElementsByTagNameNS("*","c")) {
      const address=cell.getAttribute("r")?.match(/^([A-Z]{1,2})[0-9]+$/);
      if (!address) continue;
      const column=[...address[1]].reduce((n,letter)=>n*26+letter.charCodeAt(0)-64,0)-1;
      const type=cell.getAttribute("t");
      const value=cell.getElementsByTagNameNS("*","v")[0]?.textContent || "";
      values[column]=type==="s"?shared[Number(value)] || "":type==="inlineStr"?text(cell):value;
    }
    return values;
  });
}
