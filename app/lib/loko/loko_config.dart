/// Port of this app's HTTP server.
///
/// Not the LocalSend default (53317), so that LoKoKeyboard and LocalSend can run
/// on the same phone. Discovery still uses the default multicast port, see
/// `packages/localsend_isolates/rust/src/api/discovery.rs`.
const lokoHttpPort = 53318;

/// LoKoKeyboard only sends, so every incoming transfer is declined.
const lokoDeclineIncoming = true;
