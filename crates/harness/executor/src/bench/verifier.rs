use anyhow::Result;

use harness_core::bench::Bench;
use tlsn::{
    Session,
    config::verifier::VerifierConfig,
    verifier::VerifierCommitStart,
    webpki::{CertificateDer, RootCertStore},
};
use tlsn_server_fixture_certs::CA_CERT_DER;
use tracing::{debug, info};

use crate::{IoProvider, spawn};

pub async fn bench_verifier(provider: &IoProvider, _config: &Bench) -> Result<()> {
    info!("verifier iter-boundary: start, acquiring proto io");
    let io = provider.provide_proto_io().await?;
    info!("verifier iter-boundary: proto io established, creating session");
    let mut session = Session::new(io);

    let verifier = session.new_verifier(
        VerifierConfig::builder()
            .root_store(RootCertStore {
                roots: vec![CertificateDer(CA_CERT_DER.to_vec())],
            })
            .build()?,
    )?;

    let (session, handle) = session.split();

    _ = spawn(session);

    let verifier = match verifier.commit().await? {
        VerifierCommitStart::Mpc(verifier) => {
            debug!("verifier: mpc commit done, accepting");
            verifier.accept().await?.run().await?
        }
        VerifierCommitStart::Proxy(verifier) => {
            info!("verifier iter-boundary: acquiring server io");
            let server_io = provider.provide_server_io().await?;
            info!("verifier iter-boundary: server io established");
            verifier.accept().await?.run(server_io).await?
        }
    };

    let (_, verifier) = verifier.verify().await?.accept().await?;
    verifier.close().await?;
    handle.close();
    info!("verifier iter-boundary: done, connection closed");

    Ok(())
}
