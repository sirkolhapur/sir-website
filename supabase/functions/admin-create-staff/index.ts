
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const LOGIN_DOMAIN = "sir.net.in";
const GUARD_DESIGNATION = "59dfce2a-e599-441b-8ed3-21e97a46625f";

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

const logDbError = (label: string, error: any) => {
  console.error(label, {
    code: error?.code,
    message: error?.message,
    details: error?.details,
    hint: error?.hint,
  });
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  if (req.method !== "POST") {
    return json({ success: false, error: "Method not allowed." }, 405);
  }

  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const anonKey =
    Deno.env.get("SUPABASE_ANON_KEY") ||
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY");

  if (!url || !serviceKey || !anonKey) {
    console.error("Missing required Supabase Edge Function secrets.");
    return json({ success: false, error: "Server configuration is incomplete." }, 500);
  }

  const authorization = req.headers.get("Authorization") || "";
  if (!authorization.startsWith("Bearer ")) {
    return json({ success: false, error: "Authentication required." }, 401);
  }

  const admin = createClient(url, serviceKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  const caller = createClient(url, anonKey, {
    global: { headers: { Authorization: authorization } },
    auth: { autoRefreshToken: false, persistSession: false },
  });

  try {
    const { data: authData, error: authError } = await caller.auth.getUser();

    if (authError || !authData.user) {
      return json({ success: false, error: "Invalid or expired session." }, 401);
    }

    const actorId = authData.user.id;

    const { data: profile, error: profileError } = await admin
      .from("profiles")
      .select("role")
      .eq("id", actorId)
      .maybeSingle();

    if (profileError) {
      logDbError("Admin profile lookup failed", profileError);
      return json({ success: false, error: "Unable to verify administrator permissions." }, 500);
    }

    if (profile?.role !== "admin") {
      return json({ success: false, error: "Administrator access required." }, 403);
    }

    let body: Record<string, unknown>;
    try {
      body = await req.json();
    } catch {
      return json({ success: false, error: "Invalid JSON body." }, 400);
    }

    const fullName = String(body.full_name || "").trim();
    const contactEmail = String(body.email || "").trim().toLowerCase();
    const username = String(body.login_username || "").trim().toLowerCase();
    const password = String(body.password || "");
    const phone = body.phone ? String(body.phone).trim() : null;
    const department = String(body.department || "").trim();
    const branchId = String(body.branch_id || "");
    const designationId = String(body.designation_id || "");
    const managerId = body.reporting_manager_id
      ? String(body.reporting_manager_id)
      : null;
    const isActive = body.is_active !== false;

    let employeeId = String(body.employee_id || "").trim().toUpperCase();

    if (
      !fullName ||
      fullName.length > 150 ||
      !contactEmail ||
      contactEmail.length > 254 ||
      !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(contactEmail) ||
      !/^[a-z0-9][a-z0-9._-]{0,63}$/.test(username) ||
      password.length < 12 ||
      password.length > 128 ||
      !department ||
      !branchId ||
      !designationId
    ) {
      return json({
        success: false,
        error: "Enter a valid name, contact email, login username, department, branch, designation and password of at least 12 characters.",
      }, 400);
    }

    if (
      employeeId &&
      !/^[A-Z0-9][A-Z0-9-]{0,49}$/.test(employeeId)
    ) {
      return json({
        success: false,
        error: "Employee ID may contain only letters, numbers and hyphens.",
      }, 400);
    }

    if (!employeeId) {
      employeeId = `SIR-${crypto.randomUUID().replace(/-/g, "").slice(0, 8).toUpperCase()}`;
    }

    const loginEmail = `${username}@${LOGIN_DOMAIN}`;

    if (contactEmail === loginEmail) {
      return json({
        success: false,
        error: "Personal/work contact email must be separate from the SIR login email.",
      }, 400);
    }

    // Validate branch and designation using the service-role client.
    const [
      { data: branch, error: branchError },
      { data: designation, error: designationError },
    ] = await Promise.all([
      admin
        .from("organization_branches")
        .select("id, status")
        .eq("id", branchId)
        .maybeSingle(),
      admin
        .from("staff_designations")
        .select("id, is_active, department")
        .eq("id", designationId)
        .maybeSingle(),
    ]);

    if (branchError || designationError) {
      if (branchError) logDbError("Branch lookup failed", branchError);
      if (designationError) logDbError("Designation lookup failed", designationError);

      return json({
        success: false,
        error: "Branch/designation database lookup failed. Check Edge Function logs.",
      }, 500);
    }

    if (!branch || branch.status !== "active") {
      return json({ success: false, error: "Selected branch is not active." }, 400);
    }

    if (!designation || !designation.is_active) {
      return json({ success: false, error: "Selected designation is not active." }, 400);
    }

    if (designation.department !== department) {
      return json({
        success: false,
        error: "Department does not match the selected designation.",
      }, 400);
    }

    if (managerId) {
      const { data: manager, error } = await admin
        .from("staff_members")
        .select("id, branch_id, is_active")
        .eq("id", managerId)
        .maybeSingle();

      if (error) {
        logDbError("Reporting manager lookup failed", error);
        return json({ success: false, error: "Unable to validate reporting manager." }, 500);
      }

      if (!manager || !manager.is_active || manager.branch_id !== branchId) {
        return json({
          success: false,
          error: "Reporting manager must be active in the same branch.",
        }, 400);
      }
    }

    // Check existing staff contact and employee ID.
    const [
      { data: contactMatch, error: contactError },
      { data: employeeMatch, error: employeeError },
    ] = await Promise.all([
      admin.from("staff_members").select("id").ilike("email", contactEmail).limit(1),
      admin.from("staff_members").select("id").eq("employee_id", employeeId).limit(1),
    ]);

    if (contactError || employeeError) {
      if (contactError) logDbError("Contact duplicate check failed", contactError);
      if (employeeError) logDbError("Employee ID duplicate check failed", employeeError);

      return json({ success: false, error: "Unable to check existing staff records." }, 500);
    }

    if (contactMatch?.length) {
      return json({ success: false, error: "Contact email already exists." }, 409);
    }

    if (employeeMatch?.length) {
      return json({ success: false, error: "Employee ID already exists." }, 409);
    }

    const isGuard = designation.id === GUARD_DESIGNATION;
    // Guard marker is server-controlled and checked by the token hook before any login.
    // Auth itself enforces login-email uniqueness.
    const { data: created, error: createError } =
      await admin.auth.admin.createUser({
        email: loginEmail,
        password,
        email_confirm: true,
        // Contact phone is not an authentication identifier.
        app_metadata: { account_type: isGuard ? "sir_security_guard" : "sir_staff" },
        user_metadata: {
          full_name: fullName,
          phone,
          employee_id: employeeId,
          contact_email: contactEmail,
          account_type: "sir_staff",
        },
      });

    if (createError || !created.user) {
      console.error("Staff Auth creation failed:", createError?.message);

      const authCode = createError?.code || "";
      const authMessage = (createError?.message || "").toLowerCase();
      const duplicatePhone = authCode === "phone_exists" ||
        (authMessage.includes("phone") && /already|registered|exists/.test(authMessage));
      const duplicateEmail = authCode === "email_exists" ||
        (authMessage.includes("email") && /already|registered|exists/.test(authMessage));
      const duplicateUser = authCode === "user_already_exists";

      return json({
        success: false,
        error: duplicatePhone
          ? "Authentication phone conflict. Check the staff account configuration."
          : duplicateEmail
          ? "This login ID already exists. Choose another username."
          : duplicateUser
          ? "An authentication account already exists. Verify the login ID."
          : "Unable to create the login account. Check admin-create-staff Edge Function logs.",
      }, duplicatePhone || duplicateEmail || duplicateUser ? 409 : 500);
    }

    const userId = created.user.id;

    const rollbackAuth = async () => {
      const { error } = await admin.auth.admin.deleteUser(userId);
      if (error) logDbError("Auth rollback failed", error);
    };

    if (!isActive) {
      const { error } = await admin.auth.admin.updateUserById(userId, {
        ban_duration: "876000h",
      });

      if (error) {
        logDbError("Disable staff account failed", error);
        await rollbackAuth();
        return json({ success: false, error: "Could not disable account; rollback attempted." }, 500);
      }
    }

    const { data: staff, error: staffError } = await admin
      .from("staff_members")
      .insert({
        user_id: userId,
        employee_id: employeeId,
        full_name: fullName,
        email: contactEmail,
        phone,
        department,
        designation_id: designationId,
        branch_id: branchId,
        reporting_manager_id: managerId,
        is_active: isActive,
        created_by: actorId,
      })
      .select("id, employee_id, full_name, email, branch_id, designation_id, is_active")
      .single();

    if (staffError || !staff) {
      if (staffError) logDbError("Staff row insert failed", staffError);
      await rollbackAuth();
      return json({ success: false, error: "Staff record creation failed; rollback attempted." }, 500);
    }

    const { error: assignmentError } = await admin
      .from("staff_branch_assignments")
      .insert({
        staff_member_id: staff.id,
        branch_id: branchId,
        is_primary: true,
        created_by: actorId,
      });

    if (assignmentError) {
      logDbError("Branch assignment insert failed", assignmentError);

      const { error: deleteStaffError } = await admin
        .from("staff_members")
        .delete()
        .eq("id", staff.id);

      if (deleteStaffError) logDbError("Staff rollback failed", deleteStaffError);

      await rollbackAuth();
      return json({ success: false, error: "Branch assignment failed; rollback attempted." }, 500);
    }

    // Activate guard profile only after staff and primary branch assignment exist.
    if (isGuard) {
      const {data: guardProfile,error: guardError} = await admin.from("profiles").update({role:"security_guard"}).eq("id",userId).select("id,role").single();
      if (guardError || guardProfile?.role !== "security_guard") {
        if (guardError) logDbError("Guard profile provisioning failed",guardError);
        const {error: assignmentRollbackError}=await admin.from("staff_branch_assignments").delete().eq("staff_member_id",staff.id);
        if(assignmentRollbackError) logDbError("Assignment rollback failed",assignmentRollbackError);
        const {error: staffRollbackError}=await admin.from("staff_members").delete().eq("id",staff.id);
        if(staffRollbackError) logDbError("Staff rollback failed",staffRollbackError);
        await rollbackAuth();
        return json({success:false,error:"Guard profile provisioning failed; rollback attempted."},500);
      }
    }

    const { error: auditError } = await admin
      .from("staff_audit_logs")
      .insert({
        actor_user_id: actorId,
        action: "staff.created",
        entity_type: "staff_member",
        entity_id: String(staff.id),
        details: {
          employee_id: employeeId,
          login_email: loginEmail,
          branch_id: branchId,
          designation_id: designationId,
        },
      });

    if (auditError) logDbError("Staff audit log insert failed", auditError);

    return json({
      success: true,
      staff: { ...staff, user_id: userId, login_email: loginEmail },
      login_email: loginEmail,
      audit_warning: auditError
        ? "Staff was created, but the audit log could not be written. Check Edge Function logs."
        : null,
      message: "Staff login and staff record created.",
    }, 201);
  } catch (error) {
    console.error("Unexpected admin-create-staff error:", error);
    return json({ success: false, error: "Unexpected server error. Check Edge Function logs." }, 500);
  }
});