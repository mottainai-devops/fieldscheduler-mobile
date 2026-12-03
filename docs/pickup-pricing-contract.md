# Explicit pickup pricing contract

This candidate changes client selection and persistence, not billing authority. The receiver must authenticate the principal, enforce tenant/lot entitlements, independently resolve the billing mode, service class, plan, version and price, reject stale form routes, and durably deduplicate `clientEventId` before any side effect. A body field never grants authorization.

## UI and wire fields

For PAYT, the form has no default price choice. Residential choices `res-2000` and `res-3000` are available at any base class; they do not rewrite `socioClass`. Commercial/Business choices `com-240-6000` and `com-240-8000` require the confirmed `Wheelie Bin 240L` UI label. Class is normalized independently of mode; `PAYT - Business` cannot fall through to residential because the wheelie subtype defaults to Residential. Existing and other service tiers remain visible, and can be retained locally for verification rather than silently replaced. Monthly/fixed agreements have no PAYT selector and no plan/version attached.

Native multipart fields preserve `customerType`, `lotCode`, `binQuantity`, historical `submittedFrom: FieldWorker`, and add `channel: field-scheduler-mobile`, uppercase `billingMode: PAYT|MONTHLY` and a UUID v4 `clientEventId`. Explicit choices send `pricingPlanId` and `pricingPlanVersion: t64-pricing-v1`. No amount is sent. Fixed is distinct `FIXED`; equivalent authenticated receiver support remains a release dependency and must not become immediate PAYT.

Canonical lot selection uses an exact unique code from the existing cached entitlement set, not a suffix or first numeric match. No lots or tenant permissions are added. An unresolved canonical customer lot is a blocking error.

## Durable queue

A new event ID is minted at enqueue, persisted with the complete field bag and kept unchanged on network retry, offline retry, manual retry and process restart. Drafts retain explicit choices and version; older drafts receive no default selection. Changing to an ineligible bin clears the price selection instead of substituting another one.

SQLite version 3 retains old payload bytes, form references, photos and attempts. Since this client has no authenticated historical decision verifier, all old queue rows are held locally (`failed` plus `quarantine_reason`) without synthesizing a price or historical event identity. Existing-service selections likewise hold locally with original class intact. The queue UI explains the hold and disables retry; it warns against recreating an uncertain pickup. A trusted reconciliation mechanism for those records is not implemented in this candidate. No silent reissue is permitted.

Transport validates the persisted snapshot before reading auth or preparing photos. Missing bearer credentials never send. Responses and transport exceptions are summarized without persisting raw response bodies or private route values. Local checks are defense-in-depth; they do not replace server authorization or exactly-once billing.

## Verification and limits

Run `flutter pub get`, then `flutter test --no-pub --reporter expanded` on the CI-pinned Flutter 3.19.6 SDK. Linux SQLite fixtures require the native SQLite library (typically `libsqlite3-dev`). Test-only dependencies do not ship a database server. The tests exercise actual SQLite migration/enqueue, the actual flush/manual retry engine with a synthetic sender, offline/no-auth no-send behavior, plan validation, exact lot matching and real Flutter selector widgets. No application or backend starts during tests.

`test/export_pickup_wire_test.dart` can emit actual queued multipart field maps with `FS_WIRE_OUTPUT=/tmp/fs-wire.json`; optional `FS_WIRE_LOT` overrides the default invented lot. It does not call HTTP. Test fixtures contain no real customer or account records.

This candidate is not a release. A Flutter debug asset bundle can be compiled without a device or signing. Producing/installing an APK needs the Android toolchain and separate release gates. The repository's existing release workflow runs on main pushes, version tags and manual dispatch only; do not merge, tag or dispatch as part of code review. Production identity, receiver routing/idempotency, monthly/fixed deferred behavior, historical reconciliation, signing and distribution require independent verification and authorization.
