import assert from "node:assert/strict";
import test from "node:test";
import {createDraftStore} from "../../js/sir-crm-drafts.mjs";

const setup = () => {
  const memory=new Map();
  return {getItem:key=>memory.get(key),setItem:(key,value)=>memory.set(key,value),removeItem:key=>memory.delete(key)};
};
test("same account can recover call, note and follow-up drafts and retry keys after reload",()=>{
  const storage=setup(), original=createDraftStore(storage);
  original.open("staff-one");
  original.set("call:lead",{text:"Synthetic call",next:"2026-12-03T15:30",requestId:"request"});
  original.set("note:lead",{text:"Synthetic note"});
  original.set("task:one",{next:"2026-12-03T15:30"});
  const refreshed=createDraftStore(storage);
  refreshed.open("staff-one");
  assert.equal(refreshed.get("call:lead").requestId,"request");
  assert.equal(refreshed.get("note:lead").text,"Synthetic note");
  assert.equal(refreshed.get("task:one").next,"2026-12-03T15:30");
});
test("account switch and sign out remove access to former draft contents",()=>{
  const storage=setup(), original=createDraftStore(storage);
  original.open("staff-one");
  original.set("note:lead",{text:"Synthetic note"});
  original.open("staff-two");
  assert.equal(original.get("note:lead"),undefined);
  original.open("staff-one");
  assert.equal(original.get("note:lead"),undefined);
  original.set("call:lead",{text:"Synthetic call"});
  original.clear();
  const refreshed=createDraftStore(storage);
  refreshed.open("staff-one");
  assert.equal(refreshed.get("call:lead"),undefined);
});
