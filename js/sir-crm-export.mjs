const encoder = new TextEncoder();
const xml = (value) => String(value ?? "").replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/g,"")
  .replace(/[<>&"']/g,(char)=>({"<":"&lt;",">":"&gt;","&":"&amp;",'"':"&quot;","'":"&apos;"})[char]);

function crc32(bytes) {
  let crc = -1;
  for (const value of bytes) {
    crc ^= value;
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ ((crc & 1) ? 0xedb88320 : 0);
  }
  return (crc ^ -1) >>> 0;
}

function zip(files) {
  const parts = [], directory = [];
  let offset = 0, directorySize = 0;
  for (const [path, content] of files) {
    const name = encoder.encode(path), bytes = encoder.encode(content), crc = crc32(bytes);
    const local = new DataView(new ArrayBuffer(30));
    local.setUint32(0,0x04034b50,true); local.setUint16(4,20,true);
    local.setUint32(14,crc,true); local.setUint32(18,bytes.length,true); local.setUint32(22,bytes.length,true);
    local.setUint16(26,name.length,true);
    const central = new DataView(new ArrayBuffer(46));
    central.setUint32(0,0x02014b50,true); central.setUint16(4,20,true); central.setUint16(6,20,true);
    central.setUint32(16,crc,true); central.setUint32(20,bytes.length,true); central.setUint32(24,bytes.length,true);
    central.setUint16(28,name.length,true); central.setUint32(42,offset,true);
    parts.push(local.buffer,name,bytes); directory.push(central.buffer,name);
    offset += local.byteLength + name.length + bytes.length;
    directorySize += central.byteLength + name.length;
  }
  const end = new DataView(new ArrayBuffer(22));
  end.setUint32(0,0x06054b50,true); end.setUint16(8,files.length,true); end.setUint16(10,files.length,true);
  end.setUint32(12,directorySize,true); end.setUint32(16,offset,true);
  return new Blob([...parts,...directory,end.buffer],{type:"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"});
}

export function reportWorkbook(rows) {
  const main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main";
  const relationships = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
  const packageRelationships = "http://schemas.openxmlformats.org/package/2006/relationships";
  const worksheet = rows.map((row,index)=>
    `<row r="${index+1}">${row.map(value=>typeof value==="number" && Number.isFinite(value)
      ? `<c><v>${value}</v></c>`
      : `<c t="inlineStr"><is><t xml:space="preserve">${xml(value)}</t></is></c>`).join("")}</row>`).join("");
  return zip([
    ["[Content_Types].xml",`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>`],
    ["_rels/.rels",`<Relationships xmlns="${packageRelationships}"><Relationship Id="rId1" Type="${relationships}/officeDocument" Target="xl/workbook.xml"/></Relationships>`],
    ["xl/workbook.xml",`<workbook xmlns="${main}" xmlns:r="${relationships}"><sheets><sheet name="CRM Report" sheetId="1" r:id="rId1"/></sheets></workbook>`],
    ["xl/_rels/workbook.xml.rels",`<Relationships xmlns="${packageRelationships}"><Relationship Id="rId1" Type="${relationships}/worksheet" Target="worksheets/sheet1.xml"/></Relationships>`],
    ["xl/worksheets/sheet1.xml",`<worksheet xmlns="${main}"><sheetData>${worksheet}</sheetData></worksheet>`],
  ]);
}
