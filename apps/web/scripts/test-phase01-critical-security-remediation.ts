/**
 * Phase 1 — Critical Security Remediation Regression Test Suite
 *
 * Verifies:
 * 1. Unauthenticated Server Action guards for `anonymizeCustomerAccount`,
 *    `recordInventoryMovement`, `getInventoryMovementHistory`, and `checkAndTriggerLowStockAlerts`.
 * 2. Separation of internal server-only low-stock helper (`inventory-internal.ts`) from
 *    `"use server"` Server Actions (`inventory.ts`) and `orders-core.ts` wiring.
 * 3. Forward-only SQL migration `20261210000001_phase01_critical_security_remediation.sql`
 *    invariants (`NULL` caller role rejection, `contact_submissions` RLS & `INSERT` revocation).
 * 4. Removal of secret-bearing `.env*.bak` backup files from the workspace.
 */

import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";

// Provide safe local-only env defaults if not already set so Supabase client initialization
// in unauthenticated unit checks fails closed at auth.getUser() rather than env lookup.
if (!process.env.NEXT_PUBLIC_SUPABASE_URL) {
  process.env.NEXT_PUBLIC_SUPABASE_URL = "http://127.0.0.1:54321";
}
if (!process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY) {
  process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY =
    "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZS1kZW1vIiwicm9sZSI6ImFub24iLCJleHAiOjE5ODM4MTI5OTZ9.CRXP1A7WOeoJeXxjNni43kdQwgnWNReilDMblYTn_I0";
}

let passed = 0;
let failed = 0;

async function runTest(name: string, fn: () => Promise<void> | void) {
  try {
    await fn();
    console.log(`  [PASS] ${name}`);
    passed++;
  } catch (err: any) {
    console.error(`  [FAIL] ${name}: ${err?.message || err}`);
    failed++;
  }
}

async function main() {
  console.log("================================================================================");
  console.log("PHASE 1: CRITICAL SECURITY REMEDIATION REGRESSION SUITE");
  console.log("================================================================================\n");

  const repoRoot = path.resolve(process.cwd(), "../..");
  const webRoot = path.resolve(process.cwd());

  // 1. Unauthenticated Server Action runtime checks
  await runTest("anonymizeCustomerAccount rejects unauthenticated caller with no userId param", async () => {
    const { anonymizeCustomerAccount } = await import("../lib/commerce/account");
    assert.equal(anonymizeCustomerAccount.length, 0, "anonymizeCustomerAccount must take 0 parameters");
    const res = await anonymizeCustomerAccount();
    assert.equal(res.success, false);
    assert.match(res.error || "", /Authentication required/i);
  });

  await runTest("recordInventoryMovement rejects unauthenticated caller", async () => {
    const { recordInventoryMovement } = await import("../lib/admin/inventory");
    const res = await recordInventoryMovement({
      bookId: "00000000-0000-0000-0000-000000000001",
      movementType: "ADJUSTMENT",
      quantityChange: 5,
      reason: "Unauthorized test",
    });
    assert.equal(res.success, false);
    assert.match(res.error || "", /Authentication required|Unauthorized/i);
  });

  await runTest("checkAndTriggerLowStockAlerts rejects unauthenticated caller", async () => {
    const { checkAndTriggerLowStockAlerts } = await import("../lib/admin/inventory");
    await assert.rejects(
      () => checkAndTriggerLowStockAlerts(["00000000-0000-0000-0000-000000000001"]),
      /Authentication required|Unauthorized/i
    );
  });

  await runTest("getInventoryMovementHistory rejects unauthenticated caller via requireStaffPermission", async () => {
    const { getInventoryMovementHistory } = await import("../lib/admin/inventory");
    await assert.rejects(
      () => getInventoryMovementHistory({ limit: 5 }),
      (err: any) => {
        // Next.js redirect() throws NEXT_REDIRECT when unauthenticated outside request context
        return Boolean(err?.digest?.includes("NEXT_REDIRECT") || /Authentication|redirect/i.test(String(err?.message || err)));
      }
    );
  });

  // 2. Architectural & source-level invariants
  await runTest("inventory-internal.ts is NOT a 'use server' module and orders-core.ts uses it", () => {
    const internalSrc = fs.readFileSync(path.join(webRoot, "lib/admin/inventory-internal.ts"), "utf8");
    assert.equal(/["']use server["']/.test(internalSrc), false, "inventory-internal.ts must not have 'use server'");
    assert.ok(internalSrc.includes("checkAndTriggerLowStockAlertsInternal"), "Must export internal helper");

    const ordersCoreSrc = fs.readFileSync(path.join(webRoot, "lib/commerce/orders-core.ts"), "utf8");
    assert.ok(
      ordersCoreSrc.includes('from "@/lib/admin/inventory-internal"'),
      "orders-core.ts must import from inventory-internal"
    );
    assert.equal(
      ordersCoreSrc.includes('from "@/lib/admin/inventory"'),
      false,
      "orders-core.ts must not import from 'use server' inventory.ts"
    );
  });

  await runTest("inventory.ts enforces staff permissions on all exported Server Actions", () => {
    const invSrc = fs.readFileSync(path.join(webRoot, "lib/admin/inventory.ts"), "utf8");
    assert.ok(invSrc.includes('requireStaffPermission("inventory.view")'));
    assert.ok(invSrc.includes('verifyStaffActionPermission("inventory.manage")'));
    assert.ok(invSrc.includes('verifyStaffActionPermission("inventory.view")'));
    assert.ok(invSrc.includes("p_actor_id: perm.user.id"), "Must derive actorId from authenticated staff user");
  });

  // 3. SQL migration invariants
  await runTest("Migration 20261210000001 hardens NULL caller checks and contact_submissions RLS", () => {
    const migPath = path.join(repoRoot, "supabase/migrations/20261210000001_phase01_critical_security_remediation.sql");
    assert.ok(fs.existsSync(migPath), "Migration file must exist");
    const sql = fs.readFileSync(migPath, "utf8");

    assert.ok(
      sql.includes("IF v_caller_role IS NULL OR v_caller_role NOT IN ('super_admin', 'admin')"),
      "admin_update_user_role must explicitly reject NULL caller roles"
    );
    assert.ok(
      sql.includes("v_caller_role IS DISTINCT FROM 'super_admin'"),
      "admin_update_user_role must use IS DISTINCT FROM 'super_admin'"
    );
    assert.ok(
      sql.includes("IF v_caller_role IS NULL OR v_caller_role NOT IN ('super_admin', 'admin', 'order_manager', 'warehouse_staff', 'support_staff')"),
      "get_admin_dashboard_metrics must explicitly reject NULL caller roles"
    );
    assert.ok(
      sql.includes("DROP POLICY IF EXISTS contact_submissions_insert_policy ON public.contact_submissions"),
      "Must drop permissive contact_submissions_insert_policy"
    );
    assert.ok(
      sql.includes("REVOKE INSERT ON public.contact_submissions FROM PUBLIC, anon, authenticated"),
      "Must revoke direct INSERT from anon and authenticated"
    );
    assert.ok(
      sql.includes("GRANT INSERT ON public.contact_submissions TO service_role"),
      "Must allow service_role INSERT for submitContactForm"
    );
  });

  // 4. Backup secret files removed
  await runTest("Secret-bearing .env*.bak files are removed from workspace", () => {
    const bakFiles = [
      path.join(repoRoot, ".env.pre-phase01.bak"),
      path.join(webRoot, ".env.pre-phase01.bak"),
      path.join(webRoot, ".env.local.pre-phase01.bak"),
    ];
    for (const f of bakFiles) {
      assert.equal(fs.existsSync(f), false, `Backup file must not exist: ${f}`);
    }
  });

  console.log("\n================================================================================");
  console.log(`SUMMARY: ${passed} passed, ${failed} failed`);
  console.log("================================================================================");

  if (failed > 0) {
    process.exit(1);
  }
}

main().catch((err) => {
  console.error("Fatal test error:", err);
  process.exit(1);
});
