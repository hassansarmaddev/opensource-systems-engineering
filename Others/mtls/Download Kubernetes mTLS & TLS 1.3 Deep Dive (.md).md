# Kubernetes mTLS and TLS 1.3: From kubeconfig to kube-apiserver

> **Study reference for Hassan's kubeadm lab.** This document consolidates our ClientHello/ServerHello, X25519, certificate, Wireshark, and Kubernetes authentication discussion. **Use the final TLS 1.3 Kubernetes handshake diagram from our chat alongside these notes; it is deliberately not recreated here.**
>
> **Scope:** A certificate-authenticated client connecting to `kube-apiserver` over TLS 1.3, especially the captured connection `192.168.15.20 → 192.168.15.10:6443`. Actual credentials and flags depend on your cluster.

## 1. The essential mental model

TLS solves several **different** problems. Do not confuse their keys.

| Question | Mechanism | Main material |
|---|---|---|
| How do we agree on encryption secrets over an observable network? | Ephemeral key agreement (in our capture, X25519) | Fresh ephemeral private/public key pair **on each endpoint** |
| How do we turn shared secret material into usable keys? | TLS 1.3 HKDF key schedule | ECDHE shared secret, handshake transcript, optional PSK |
| How do we protect traffic? | Symmetric authenticated encryption | Derived client/server handshake and application traffic keys; here AES-256-GCM |
| How does the client know it reached the correct API server? | Server certificate verification and CertificateVerify | Server certificate, corresponding server private key, trusted CA(s) |
| How does the API server know the client identity? | Client certificate authentication (if configured and used) | Client certificate, corresponding client private key, trusted client CA(s) |
| Can the authenticated identity perform the API request? | Kubernetes authorization (commonly RBAC) | User/groups and authorization policies |

**Memory trick:** X25519 = **agree on secret**; HKDF = **derive keys**; AES-GCM = **protect data**; Certificate = **claim identity**; CertificateVerify = **prove possession**; CA = **decide whom to trust**; RBAC = **decide what is allowed**.

**Critical distinction:** The X25519 ephemeral key pair is *not* the key pair embedded in a certificate or kubeconfig. The latter is an authentication credential. Neither private key is transmitted during the TLS handshake.

## 2. What is already present before a connection?

### 2.1 Client side: kubeconfig

A kubeconfig is a **client configuration file**, usually `~/.kube/config`, but it may be `/etc/kubernetes/admin.conf` or another file specified by `KUBECONFIG` or `--kubeconfig`. Its `clusters`, `users`, and `contexts` entries tell the client which API endpoint to contact and which credentials to use.

Illustrative example, **not real credentials**:

```yaml
apiVersion: v1
kind: Config
clusters:
- name: lab
  cluster:
    server: https://192.168.15.10:6443
    certificate-authority-data: <BASE64_PEM_CA_CERTIFICATE>
users:
- name: lab-client
  user:
    client-certificate-data: <BASE64_PEM_CLIENT_CERTIFICATE>
    client-key-data: <BASE64_PEM_CLIENT_PRIVATE_KEY>
contexts:
- name: lab-context
  context:
    cluster: lab
    user: lab-client
current-context: lab-context
```

- **`server`**: address of the API server. It is not a certificate or a key.
- **`certificate-authority-data`**: CA certificate(s) that the client uses to validate the **server's** certificate. This contains **public** certificate information, not the CA's private signing key.
- **`client-certificate-data`**: the **client's** X.509 certificate, including its public authentication key and identity attributes. This can be sent to the server during client authentication.
- **`client-key-data`**: the **client's private authentication key**. It stays on the client. For TLS 1.3 certificate authentication, it signs the handshake transcript in `CertificateVerify`; it is not uploaded or used to encrypt a premaster secret.
- **`contexts`**: choose the cluster/user pairing. A context name is not itself a TLS identity.

Kubeconfig can instead reference files using `certificate-authority`, `client-certificate`, and `client-key`. It can also use tokens or exec plugins instead of a client certificate. **Not every Kubernetes TLS connection is mTLS.** Base64 is an encoding, **not encryption**: protect kubeconfig files containing private keys.

### 2.2 API server side: kubeadm static Pod manifest and PKI

In a typical kubeadm control plane, the API server is a static Pod configured by `/etc/kubernetes/manifests/kube-apiserver.yaml`. This is **not** the same file as the client's kubeconfig, and a separately named `config.yaml` could instead be an input to `kubeadm init`.

Typical API server flags include:

```text
--secure-port=6443
--tls-cert-file=/etc/kubernetes/pki/apiserver.crt
--tls-private-key-file=/etc/kubernetes/pki/apiserver.key
--client-ca-file=/etc/kubernetes/pki/ca.crt
```

- **`--tls-cert-file`**: API server's **server certificate** presented to clients.
- **`--tls-private-key-file`**: corresponding **server authentication private key**, used to prove possession in TLS `CertificateVerify`. It is not sent to clients.
- **`--client-ca-file`**: CA certificate bundle used by the API server to **verify incoming client certificates**. This is a trust anchor, not the client private key.
- **`--secure-port`**: HTTPS listening port.

The **client's trusted server CA** and the **server's trusted client CA** have opposite directions of trust. They may be the same CA in a simple kubeadm lab, but **they do not have to be**.

A CA private key such as `ca.key`, where present, is used to **sign/issue certificates** during provisioning or renewal. It is **not** sent during handshakes, and it is **not** needed by a TLS peer merely to verify a certificate. `ca.crt` is the public certificate used for trust verification.

### 2.3 Typical kubeadm PKI files and roles

| Example file | What it is for |
|---|---|
| `/etc/kubernetes/pki/ca.crt` | Kubernetes cluster CA public certificate / trust anchor |
| `/etc/kubernetes/pki/ca.key` | CA private signing key, if locally managed; highly sensitive |
| `/etc/kubernetes/pki/apiserver.crt` | API server's TLS server certificate |
| `/etc/kubernetes/pki/apiserver.key` | API server's corresponding private authentication key |
| `/etc/kubernetes/admin.conf` | kubeconfig commonly containing administrative client credentials |
| `/etc/kubernetes/controller-manager.conf`, `scheduler.conf` | kubeconfigs for control-plane components |
| `/etc/kubernetes/pki/apiserver-etcd-client.crt` and `.key` | API server **acting as a client** when connecting to etcd |
| `/etc/kubernetes/pki/etcd/` | etcd CA, server, peer, and client-related PKI files in a typical local-etcd kubeadm setup |

**A component can be both a TLS server and a TLS client depending on the connection.** For `kubectl → kube-apiserver`, the API server is the TLS server. For `kube-apiserver → etcd`, the API server is a TLS client. Different certificates may be involved.

## 3. What gets created dynamically during the TLS 1.3 handshake?

In a fresh X25519-based full handshake, **both endpoints generate an ephemeral X25519 private/public key pair**. Their private values stay local. Their public key shares are exchanged in the two Hello messages.

Conceptually:

```text
Client: shared_secret = X25519(client_ephemeral_private, server_ephemeral_public)
Server: shared_secret = X25519(server_ephemeral_private, client_ephemeral_public)

Both results are the SAME shared secret.
No endpoint sends its private key or the shared secret over the network.
```

The actual cryptographic operation is scalar multiplication, not ordinary addition. TLS 1.3 then runs an **HKDF-based key schedule**, incorporating the shared secret and handshake transcript hashes, to derive **direction-specific handshake traffic secrets/keys**. At a later stage it derives **application traffic secrets/keys**. A resumed or PSK-based handshake has additional key-schedule inputs and may differ.

**Why this is valuable:** A network observer can see both X25519 public shares but cannot feasibly derive the shared secret from them. This also provides forward secrecy for properly implemented ephemeral exchanges, even if a long-term certificate key is compromised later.

**Don't mix up algorithms:**
- `X25519`: key agreement; public shares are commonly 32 bytes.
- `Ed25519`, `ECDSA`, `RSA-PSS`: possible digital **signature** schemes for certificate authentication.
- `AES-256-GCM`: symmetric authenticated encryption, using derived traffic keys.
- `SHA-384`: hash used by the selected TLS 1.3 cipher suite's key schedule.

The certificate key is generally provisioned and reused until rotated. Ephemeral key agreement is ordinarily fresh per full handshake. **The certificate private key is for signing/proof of possession in this TLS 1.3 flow, not for directly encrypting application traffic.** A CA private key is also a signing key, but for **issuing certificates**, which is a separate activity.

## 4. TLS 1.3 packet-by-packet: where the certificates appear

Refer to the **final Kubernetes TLS 1.3 diagram in our conversation**. The sequence below describes a full, certificate-based TLS 1.3 handshake with client authentication requested; resumed handshakes can differ.

| Stage | Direction | Message | Important evidence |
|---|---|---|---|
| 0 | Both | TCP SYN / SYN-ACK / ACK | TCP transport established; no TLS security yet |
| 1 | Client → Server | **ClientHello** (plaintext) | Supported versions, cipher suites, supported groups, client `key_share`, signature algorithms, optional SNI/ALPN |
| 2 | Server → Client | **ServerHello** (plaintext) | Selected TLS version and cipher, server `key_share` |
| 3 | Local on both | **X25519 + HKDF** | Same shared secret calculated independently; handshake traffic keys derived |
| 4 | Server → Client | **EncryptedExtensions** (encrypted) | Additional negotiated settings, possibly empty |
| 5 | Server → Client | **CertificateRequest** (encrypted, if requesting client cert) | Supported client signature schemes; optional CA hints |
| 6 | Server → Client | **Certificate** (encrypted) | Server certificate chain, usually leaf and intermediates |
| 7 | Server → Client | **CertificateVerify** (encrypted) | Signature proving possession of server certificate private key |
| 8 | Server → Client | **Finished** (encrypted) | Authenticated confirmation of handshake transcript |
| 9 | Client → Server | **Certificate**, **CertificateVerify** (encrypted, if presenting client cert) | Client certificate and private-key possession proof |
| 10 | Client → Server | **Finished** (encrypted) | Client confirms handshake; exact preceding messages depend on authentication mode |
| 11 | Both directions | **Application Data** (encrypted) | API requests and responses under application traffic keys |

**The certificates are not sent in ServerHello.** TLS 1.3 encrypts the subsequent certificate and authentication messages with handshake traffic keys. The server certificate is **not normally a root CA certificate**: the peer builds and validates a chain to a locally trusted root. A server may omit the root from its transmitted chain.

**CertificateRequest is a request, not the client's certificate.** Seeing it means the server requested client authentication; it does **not by itself prove** that the client supplied a certificate or was accepted. A TLS client may be permitted to send an empty Certificate message depending on server policy; Kubernetes can also support other authentication methods. Verify the later messages and API result.

### 4.1 What actually gets checked?

**Client validating server:**
1. Verify certificate signatures up to a trusted CA.
2. Check validity, intended server name (DNS/IP SAN), and relevant usage constraints.
3. Verify `CertificateVerify` with the server certificate's public key.
4. Verify the server's `Finished` message.

**Server validating client certificate (when presented):**
1. Verify certificate chain against configured client trust anchors and applicable constraints.
2. Verify client's `CertificateVerify` signature using its certificate's public key.
3. Verify client's `Finished` message.
4. Map the certificate to a Kubernetes identity, then run authorization for the requested API operation.

In Kubernetes X.509 client authentication, the certificate subject's **CN** commonly supplies the username and **O** supplies group membership. The API server's authorizer, often RBAC, evaluates permissions **after** authentication. **Successful TLS does not imply permission to list Pods.**

### 4.2 SSH analogy: similar mathematics, different key roles

With your SSH `id_ed25519` and `id_ed25519.pub`, the private key signs to prove the client's identity and the server verifies using an authorized public key. TLS certificate private keys serve a comparable **authentication** purpose. Both SSH and TLS also perform **separate key exchange** to establish encryption secrets. Don't mistake an SSH authentication key or a kubeconfig client private key for the ephemeral X25519 share used to derive TLS traffic keys.

## 5. Your actual Wireshark capture: field-by-field checkpoints

The earlier `pcap.json` discussed in this chat represents a TCP connection from `192.168.15.20:51432` to `192.168.15.10:6443` with TLS stream index `0`. These are **capture observations**, not proof of your live cluster's current configuration.

### 5.1 ClientHello: what the client proposed

- Packet/frame **4** in the export: TLS handshake type `1` (ClientHello).
- SNI: `kubernetes.default.svc`.
- Offered cipher suites include `0x1302` (AES-256-GCM/SHA-384), `0x1303` (CHACHA20-POLY1305/SHA-256), `0x1301` (AES-128-GCM/SHA-256); `0x00ff` is the renegotiation signaling value, not a usable TLS 1.3 cipher.
- `supported_versions` includes TLS 1.3 (`0x0304`).
- `key_share`: X25519 (`29`), with a 32-byte client public value.
- `signature_algorithms`: what the client can accept for handshake authentication.
- JA3: `f146948b4a599d4d7ddf071b74696983`.

**Look for:** a list of **offers**, not the negotiated selection. SNI is the hostname the client asks for, not proof that the server owns it.

### 5.2 ServerHello: what the server selected

- Packet/frame **6**: handshake type `2` (ServerHello).
- `supported_versions`: `0x0304` = **TLS 1.3**.
- Selected cipher: `0x1302` = **TLS_AES_256_GCM_SHA384**.
- `key_share`: X25519 (`29`) with a 32-byte **server** public value.
- `legacy_version`: `0x0303` = 771 decimal, displayed as TLS 1.2 for compatibility; **do not interpret it as negotiated TLS 1.2**.
- JA3S fullstring: `771,4866,43-51`; JA3S hash: `15af977ce25de452b96affa2addb1036`.

**JA3 fingerprints ClientHello; JA3S fingerprints ServerHello.** They are fingerprints of TLS behavior, not unique identities or evidence of trust.

### 5.3 EncryptedExtensions: your step 4

- Frame **10**: `Opaque Type: Application Data (23)` on the wire, decrypted inner `Content Type: Handshake (22)`.
- Handshake type **8** (`EncryptedExtensions`), handshake length **2**, extensions length **0**.
- **Zero extensions is valid**: this message has no extra negotiated settings. You are not missing a field.
- Seeing the decoded inner handshake strongly indicates that the export/dissector had the needed TLS secrets or equivalent decrypted information. A fresh Wireshark instance without secrets may show only encrypted Application Data.

### 5.4 CertificateRequest: your step 5

- Frame **12**: encrypted handshake type **13** (`CertificateRequest`).
- Request context length **0**: normal in the initial handshake.
- Extensions length **38**; `signature_algorithms` extension length **34**, listing **16** signature schemes.
- Examples: `ecdsa_secp256r1_sha256`, `ed25519`, `rsa_pss_rsae_sha256`, and others.
- These specify acceptable **authentication signatures**, **not** AES cipher suites or X25519 groups.
- No CA-list extension is visible in the displayed request; that does not imply that the server has no locally configured client CA.

**Look next for:** server `Certificate`, `CertificateVerify`, `Finished`, then the client's response. Your JSON export includes decoded certificate-related records after the request. Do not conclude that mTLS succeeded from CertificateRequest alone.

### 5.5 TLS record lengths and apparent TLS 1.2 labels

Your ServerHello TCP payload was **127 bytes**: a **5-byte TLS record header** + **122-byte record fragment**. The fragment contains a **4-byte handshake header** + **118-byte ServerHello body**. This is a useful nested-protocol sanity check.

TLS 1.3 intentionally uses `0x0303` in legacy version fields. The `supported_versions` extension carries the actual negotiated version. After ServerHello, encrypted records commonly have outer type **23** (`application_data`), even when their decrypted inner content is a **handshake** message.

### 5.6 Don't mix TLS 1.2 and TLS 1.3 diagrams

The older image discussed in chat showed `ServerHelloDone`, `ClientKeyExchange`, and RSA-encrypted premaster-secret logic, characteristic of an older **TLS 1.2 RSA key-exchange** flow. It is **not** the mechanism in this captured TLS 1.3 X25519 handshake. TLS 1.2 also supports ephemeral Diffie-Hellman, so not all TLS 1.2 connections use RSA key transport.

## 6. How this maps to a real Kubernetes API request

When `kubectl get pods` runs with a certificate-based kubeconfig:

1. `kubectl` reads the active context and API endpoint from kubeconfig.
2. It uses the configured CA to validate the **API server's** TLS certificate.
3. TLS negotiates cipher/key agreement, including ephemeral X25519 in the captured example.
4. The server sends its certificate and proof of possession; the client verifies them.
5. If the server requests a client certificate and `kubectl` has one configured, the client presents it and signs the handshake transcript with the **client private key** from kubeconfig.
6. The API server validates the client's certificate chain and signature, maps identity attributes, and authenticates the request.
7. The authorization layer (often RBAC) decides whether the authenticated identity may list Pods in the requested namespace.
8. API request and response travel in **encrypted application records**.

**Important nuance:** The API server may request a certificate without requiring one for every client; token authentication and other methods can coexist. CertificateRequest means **requested**, not automatically **mandatory** or **successfully supplied**.

## 7. Troubleshooting reasoning: separate the layers

| Symptom | Investigate first |
|---|---|
| TCP connection refused or timeout | Reachability, port 6443, listening API server, firewall |
| TLS unknown CA / certificate signed by unknown authority | Client's trusted CA vs server certificate chain; or server's trusted client CA vs client cert |
| TLS name mismatch | `server` URL and server certificate DNS/IP SANs |
| TLS handshake/signature failure | Certificate/private-key match, certificate validity and usages, supported signature schemes |
| HTTP 401 Unauthorized | Kubernetes authentication credentials, identity mapping, token/certificate configuration |
| HTTP 403 Forbidden | Kubernetes authorization/RBAC; TLS may already be fine |
| Wireshark only shows Application Data after ServerHello | Expected TLS 1.3 encryption; inspect secrets/decryption configuration, not necessarily a malformed handshake |

## 8. Hands-on kubeadm lab commands (read-only first)

> **Safety:** Run on a lab control-plane node with appropriate privileges. The commands below are for **inspection**, not rotation or modification. **Never paste private-key contents, raw `client-key-data`, or a complete `kubectl config view --raw` into chat or public notes.** `sudo` may be required. Execute one command at a time and compare output to the concepts above.

### 8.1 See the active kubeconfig context and API server

```bash
kubectl config current-context
kubectl config view --minify
```

The second command normally redacts sensitive credentials. Look for `server`, CA settings, current context, and user credential *types*. Avoid `--raw` when sharing output.

### 8.2 Inspect kube-apiserver TLS-related flags

```bash
sudo grep -E -- '--(secure-port|tls-cert-file|tls-private-key-file|client-ca-file|requestheader-client-ca-file|etcd-cafile|etcd-certfile|etcd-keyfile)=' /etc/kubernetes/manifests/kube-apiserver.yaml
```

Read the file paths, **not the key contents**. `requestheader-client-ca-file` belongs to front-proxy/request-header authentication and is distinct from ordinary `--client-ca-file`. The etcd flags illustrate the API server acting as an **etcd client**.

### 8.3 List certificate files without opening private keys

```bash
sudo find /etc/kubernetes/pki -type f \( -name '*.crt' -o -name '*.key' \) -printf '%p\n' | sort
```

The filenames tell you which credentials exist; a `.key` filename alone does not prove which process currently uses it.

### 8.4 Inspect the API server certificate safely

```bash
sudo openssl x509 -in /etc/kubernetes/pki/apiserver.crt -noout -subject -issuer -dates -ext subjectAltName -ext extendedKeyUsage
```

Check **subject**, **issuer**, **expiration**, **DNS/IP SANs**, and usage. Some certificates omit certain extensions; OpenSSL may report that an extension is absent.

### 8.5 Inspect the cluster CA certificate (public data)

```bash
sudo openssl x509 -in /etc/kubernetes/pki/ca.crt -noout -subject -issuer -dates -text | grep -A3 'Basic Constraints'
```

Look for `CA:TRUE`. The CA certificate is public trust material; the corresponding **CA private key** must remain protected.

### 8.6 Check kubeadm certificate expiry

```bash
sudo kubeadm certs check-expiration
```

This checks kubeadm-managed certificate expiration; it is not a TLS packet capture or proof that a particular connection succeeded.

### 8.7 Inspect the admin client certificate *without printing its private key*

```bash
sudo kubectl --kubeconfig=/etc/kubernetes/admin.conf config view --raw -o jsonpath='{.users[0].user.client-certificate-data}' | base64 -d | openssl x509 -noout -subject -issuer -dates -ext extendedKeyUsage
```

This reads and decodes only the embedded **client certificate**, not `client-key-data`. The `[0]` index assumes the desired user is the first user entry; inspect the kubeconfig user list if it differs. Some kubeconfigs use file paths or other authentication mechanisms, in which case this pipeline does not apply.

### 8.8 Confirm Kubernetes identity and authorization separately

```bash
kubectl auth whoami
kubectl auth can-i list pods --namespace default
```

`whoami` reports the identity as recognized by the API server when supported and authorized. `can-i` tests authorization. A successful TLS handshake does **not** guarantee the second command says `yes`.

### 8.9 Wireshark display filters for your handshake

```text
tcp.port == 6443
tls.handshake.type == 1
tls.handshake.type == 2
tls.handshake.type == 13
tls.handshake.type == 11
tls.handshake.type == 15
tls.handshake.type == 20
```

These are **alternative display filters**, not shell commands. Handshake types are ClientHello (1), ServerHello (2), CertificateRequest (13), Certificate (11), CertificateVerify (15), Finished (20). For encrypted TLS 1.3 records, the handshake type may not be filterable unless Wireshark has successfully decrypted them. To focus on one TCP flow, use `tcp.stream == 0` for the example capture, or choose the stream number in your own capture.

### 8.10 When Wireshark does not decode encrypted certificates

The initial Hello messages are normally visible, but the TLS 1.3 Certificate/CertificateVerify/Finished messages are encrypted. Wireshark needs the **appropriate TLS traffic secrets** (for example, from an authorized test endpoint's key log) to decode them. **Possessing only the API server certificate or long-term private key does not decrypt an X25519 TLS 1.3 session.** Avoid collecting session secrets on production systems; use an isolated lab and protect any diagnostic key logs.

## 9. Quick review questions

1. Which key appears in the ClientHello `key_share`: kubeconfig's certificate public key or a fresh ephemeral X25519 public value?
2. Why do the client and server compute the same shared secret without sending it?
3. What is the difference between the API server's `--tls-private-key-file` and `--client-ca-file`?
4. What does `CertificateRequest` prove, and what does it **not** prove?
5. Why is `Opaque Type: Application Data (23)` compatible with an encrypted `Certificate` handshake message?
6. What distinguishes a certificate validation failure from an RBAC `Forbidden` response?

**Answers in one line:** (1) ephemeral X25519 share; (2) Diffie-Hellman key agreement; (3) server signing key vs client trust CA; (4) request for a client cert, not successful client authentication; (5) TLS 1.3 encrypts the inner content type; (6) TLS/authentication versus authorization.

## 10. Authoritative references

- [RFC 8446: TLS 1.3](https://www.rfc-editor.org/rfc/rfc8446)
- [RFC 8448: Example TLS 1.3 handshake traces](https://www.rfc-editor.org/rfc/rfc8448)
- [Kubernetes: PKI certificates and requirements](https://kubernetes.io/docs/setup/best-practices/certificates/)
- [Kubernetes: Certificate management with kubeadm](https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/)
- [Kubernetes: kubeconfig v1 specification](https://kubernetes.io/docs/reference/config-api/kubeconfig.v1/)
- [Kubernetes: Organizing cluster access using kubeconfig](https://kubernetes.io/docs/concepts/configuration/organize-cluster-access-kubeconfig/)
- [Kubernetes: Issue a certificate for an API client](https://kubernetes.io/docs/tasks/tls/certificate-issue-client-csr/)

> **Visual attribution:** The final TLS 1.3 Kubernetes handshake diagram referenced in this document was generated with Microsoft Copilot. This Markdown file does not recreate or embed the diagram.
