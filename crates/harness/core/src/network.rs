use std::net::Ipv4Addr;

use ipnet::Ipv4Net;
use serde::{Deserialize, Serialize};

pub const PORT_PROTO: u16 = 8000;
pub const PORT_APP_SERVER: u16 = 8000;
pub const PORT_PROXY: u16 = 8000;
pub const PORT_WASM_SERVER: u16 = 8080;
pub const PORT_RPC: u16 = 8000;
pub const PORT_BROWSER: u16 = 8001;
pub const NS_0: &str = "tlsn-ns0";
pub const NS_1: &str = "tlsn-ns1";
pub const NS_APP: &str = "tlsn-nsapp";
pub const BRIDGE: &str = "tlsn-br";
pub const VETH_PROTO_0: &str = "tlsn-vethp0";
pub const VETH_PROTO_1: &str = "tlsn-vethp1";
pub const VETH_RPC_0: &str = "tlsn-vethr0";
pub const VETH_RPC_1: &str = "tlsn-vethr1";
pub const VETH_PROTO_PROXY: &str = "tlsn-vethppx";
pub const VETH_APP_PROXY: &str = "tlsn-vethapx";
pub const VETH_APP: &str = "tlsn-vethapp";
pub const VETH_APP_0: &str = "tlsn-vethapp0";
pub const VETH_APP_1: &str = "tlsn-vethapp1";

/// Which groups of level-independent (`eprintln!`/`console.log`)
/// hang-hunt breadcrumbs are active, toggled via the `HARNESS_BREADCRUMBS`
/// env var (comma-separated group names) read once on the host and
/// threaded to every process (native executor via the `CONFIG` env var,
/// wasm executor via the `page.evaluate` config JSON) since it rides
/// along inside [`NetworkConfig`].
#[derive(Debug, Clone, Copy, Default, Serialize, Deserialize)]
pub struct BreadcrumbGroups {
    /// RPC-boundary layer: host<->page command roundtrip (`rpc.rs`) and
    /// the in-process command-dispatch entry point (`executor/src/lib.rs`).
    pub rpc: bool,
    /// Native verifier accept-side: proto listener bind/accept and the
    /// mpc-commit accept point (`provider.rs` native block, `basic.rs`).
    pub verifier: bool,
    /// Wasm prover dial-side: server/proto websocket dial points
    /// (`provider.rs` wasm block, via direct `console.log`).
    pub wasm: bool,
}

impl BreadcrumbGroups {
    /// Reads `HARNESS_BREADCRUMBS` (e.g. `"rpc,verifier,wasm"`). Missing,
    /// empty, or unset -> all groups off (byte-stock, no prints).
    /// Unknown group names are ignored (with a warning) rather than
    /// erroring, so typos fail open to "no breadcrumbs" not a crash.
    pub fn from_env() -> Self {
        Self::parse(&std::env::var("HARNESS_BREADCRUMBS").unwrap_or_default())
    }

    pub fn parse(raw: &str) -> Self {
        let mut groups = Self::default();
        for tok in raw.split(',').map(str::trim) {
            match tok {
                "" => {}
                "rpc" => groups.rpc = true,
                "verifier" => groups.verifier = true,
                "wasm" => groups.wasm = true,
                other => {
                    eprintln!("[breadcrumb] warning: unknown HARNESS_BREADCRUMBS group '{other}'")
                }
            }
        }
        groups
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NetworkConfig {
    pub subnet: Ipv4Net,
    pub wasm: (Ipv4Addr, u16),
    pub host: Ipv4Addr,
    pub proto_proxy: (Ipv4Addr, u16),
    pub app_proxy: (Ipv4Addr, u16),
    pub rpc_0: (Ipv4Addr, u16),
    pub rpc_1: (Ipv4Addr, u16),
    pub proto_0: (Ipv4Addr, u16),
    pub proto_1: (Ipv4Addr, u16),
    pub app: (Ipv4Addr, u16),
    pub app_0: Ipv4Addr,
    pub app_1: Ipv4Addr,
    #[serde(default)]
    pub breadcrumbs: BreadcrumbGroups,
}

impl NetworkConfig {
    pub fn new(subnet: Ipv4Net) -> Self {
        let mut hosts = subnet.hosts();
        Self {
            subnet,
            host: hosts.next().unwrap(),
            wasm: (Ipv4Addr::new(127, 0, 0, 1), PORT_WASM_SERVER),
            proto_proxy: (hosts.next().unwrap(), PORT_PROXY),
            app_proxy: (hosts.next().unwrap(), PORT_PROXY),
            rpc_0: (hosts.next().unwrap(), PORT_RPC),
            rpc_1: (hosts.next().unwrap(), PORT_RPC),
            proto_0: (hosts.next().unwrap(), PORT_PROTO),
            proto_1: (hosts.next().unwrap(), PORT_PROTO),
            app: (hosts.next().unwrap(), PORT_APP_SERVER),
            app_0: hosts.next().unwrap(),
            app_1: hosts.next().unwrap(),
            breadcrumbs: BreadcrumbGroups::from_env(),
        }
    }
}
