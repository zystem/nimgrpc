## TLS for nimgrpc: the package bearssl_tls (TLS 1.3 and 1.2 on BearSSL, I/O-free), with the ALPN
## protocol of gRPC. Everything of bearssl_tls is exported: `TlsConfig`, `tlsClientConfig`,
## `tlsServerConfig` and the rest are its own. The adapters make every connection with
## `grpcAlpn`, so a peer that does not negotiate h2 is refused.

import pkg/bearssl_tls
export bearssl_tls

const grpcAlpn* = ["h2"]   ## the only ALPN protocol gRPC speaks
