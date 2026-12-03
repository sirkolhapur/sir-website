import test from "node:test";
import assert from "node:assert/strict";
import {validateAdminLeads} from "../../js/sir-admin-lead-import.mjs";
const headers=["Student Name","School Name","Student Contact"];
test("three columns map to existing CRM schema",()=>{
 const [e]=validateAdminLeads([headers,["Sample","School","+91 9876543210"]]);
 assert.equal(e.status,"valid");assert.deepEqual(e.row,{row_number:1,student_name:"Sample",school_name:"School",phone:"9876543210",source:"other"});
});
test("reordered columns and whitespace",()=>assert.equal(validateAdminLeads([[" Student Contact ","School Name","Student Name"],["9876543210","School","Sample"]])[0].status,"valid"));
test("reject missing or repeated headers",()=>{assert.throws(()=>validateAdminLeads([["Student Name","Student Contact"]]));assert.throws(()=>validateAdminLeads([[...headers,"Student Contact"]]));});
test("reject blank school and invalid phone",()=>assert.deepEqual(validateAdminLeads([headers,["A","","9876543210"],["B","School","1234567890"]]).map(e=>e.status),["invalid","invalid"]));
test("duplicate and blank rows",()=>assert.deepEqual(validateAdminLeads([headers,["A","School","9876543210"],[],["a","School","9876543210"]]).map(e=>e.status),["valid","duplicate"]));
test("5000 row limit",()=>assert.throws(()=>validateAdminLeads([headers,...Array.from({length:5001},()=>["A","School","9876543210"])])));
