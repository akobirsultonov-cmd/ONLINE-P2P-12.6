# P2P Offline — Cloud Sync Pro (TEST ONLY)

iOS 2.10.7 (Build 73) + Cloudflare Worker V30.29, based on 2.10.6 and V30.28.

## IMPORTANT — DO NOT DEPLOY DIRECTLY TO LIVE D1

1. Back up live server (`Sync Center → Backup Vault → Download`) and iPhone (`Settings → Export`).
2. Create a separate Cloudflare Worker with a **separate D1** and test credentials. A separate Worker bound to the live D1 is NOT a safe test.
3. Initialize test D1 with the reference web JSON containing 24 operations using the existing web interface; use original files, not the merged fixture.
4. Build iOS ZIP in Codemagic (keep Bundle ID and valid signing; use TEST domain in CloudSyncPro.swift for isolated testing).
5. Connect a test Web Admin token, open `More → Cloud Sync Pro`, compare: 24 local, 24 server, 22 common, 2 local-only, 2 server-only, 26 merged.
6. Confirm manually. Verify all 26 unique IDs and 415165 USD / 55903 TJS on TEST server and iPhone.
7. Verify adding a new operation on iPhone syncs to web; adding a new operation in web syncs to iPhone while foreground.
8. Test conflicts by editing a shared operation on either side. Auto-sync must refuse and turn off.

## Guarantees / restrictions
- Server uses **existing p2p_meta + p2p_chunks**, not a second transactions database.
- Server keeps full before-write D1 Backup Vault snapshot for each nonempty mobile merge; fails closed when >2MB.
- iOS saves a full local JSON recovery file in Documents/CloudSync-Recovery before replacing.
- No deletion propagation or silent conflict resolution. Existing same-ID divergent records are blocked.
- Duplicate transaction numbers (e.g. OP-20261225-0001) are kept as separate operations by UUID; review them manually.
- Automatic foreground polling every ~20s after the first confirmed merge. No background sync guarantee.
- **Client-side test build has production host hard-coded**, change both URL files for tests and provision token against TEST server. NEVER install a test app targeting prod while testing.
- No macOS/Xcode/iPhone build was performed here; syntax and deterministic reconciliation tests only.
- Attachments remain in JSON and count against D1 Backup Vault 2MB limit.
- Web Admin token is exclusively accepted on /api/mobile-sync; it does not grant web login.
- Potential server concurrency is protected by expected version, but verify in Workers+D1 runtime before using real funds.
