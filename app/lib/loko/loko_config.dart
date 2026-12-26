/// Port of this app's HTTP server.
///
/// Not the LocalSend default (53317), so that LoKoKeyboard and LocalSend can run
/// on the same phone. Discovery still uses the default multicast port, see
/// `packages/localsend_isolates/rust/src/api/discovery.rs`.
const lokoHttpPort = 53318;

/// LoKoKeyboard only sends, so every incoming transfer is declined.
const lokoDeclineIncoming = true;

/// How long discovery waits for a device to answer, in milliseconds. LocalSend's
/// default of 500 can miss a slow e-reader, and there is no settings screen here
/// to raise it. Higher values slow down the subnet scan.
const lokoDiscoveryTimeoutMs = 2000;
