# Bind

Ansible playbook that deploys **BIND** on Linux as a **forward-only** caching DNS resolver,
with **query + response logging** forwarded to Splunk. At run time it asks which DNS
forwarders to configure.

Supported: Debian 12+, Ubuntu 22.04/24.04 and RHEL / Rocky / Alma 9.

### Which BIND packages are used

Response logging needs BIND built with **dnstap**. Ubuntu's own `bind9` and RHEL's own
`bind` packages are built without it, so by default (`bind_package_source: auto`):

| OS | BIND source |
|---|---|
| Ubuntu 22.04 / 24.04 | ISC's official PPA `ppa:isc/bind-esv` (BIND 9.20 ESV) |
| RHEL / Rocky / Alma 9 | ISC's official COPR `isc/bind-esv` (BIND 9.20 ESV, needs EPEL for jemalloc) |
| Debian 12 / 13 | Debian's own `bind9` (built with dnstap) |

ISC is the maintainer of BIND. The 9.20 ESV branch is supported until mid-2028. A server that
already has the distro BIND is upgraded to ISC's build on the first run. Point
`bind_isc_ppa` / `bind_isc_copr_baseurl` at an internal mirror if servers have no internet access.

On RHEL, ISC's packages install as a software collection: config
`/etc/opt/isc/scls/isc-bind/named.conf`, service `isc-bind-named`, binaries under
`/opt/isc/isc-bind/root/`.

## Layout

```
site.yml                         # entry playbook (prompts for forwarders)
inventory/hosts.ini              # put your target host(s) under [dns_servers]
inventory/group_vars/dns_servers.yml  # REQUIRED settings: allowed client networks, TLS
.github/workflows/ci.yml         # ansible-lint + real deploy test on Ubuntu 22.04/24.04
roles/bind_forwarder/
  defaults/main.yml              # tunables (clients, DNSSEC, logging, Splunk target, ...)
  vars/{Debian,RedHat}.yml       # per-distro packages, paths, users, service name
  tasks/main.yml                 # install, configure, validate, start
  tasks/logging.yml              # Vector, rsyslog, log dirs, AppArmor
  tasks/selinux.yml              # SELinux labels + policy module (RHEL)
  tasks/firewall.yml             # opens 53/tcp+udp in firewalld or ufw if active
  tasks/verify.yml               # test query, check it was logged, check Splunk reachability
  files/bind_dnstap.te           # SELinux policy: named -> Vector dnstap socket
  templates/                     # BIND, Vector and rsyslog configs
```

## Usage

1. Add your server to `inventory/hosts.ini`:
   ```ini
   [dns_servers]
   dns1 ansible_host=192.168.1.10 ansible_user=admin
   ```
   SSH host key checking is on: connect once with `ssh` (or add the key to
   `known_hosts`) before the first run.
2. Set the client networks allowed to use the server in
   `inventory/group_vars/dns_servers.yml` (required; the playbook stops if it is empty,
   and refuses `any`):
   ```yaml
   bind_allowed_clients:
     - localhost
     - 10.0.0.0/8
   ```
3. Run the playbook. You will be asked for the forwarders:
   ```
   $ ansible-playbook site.yml -K
   Enter the DNS forwarder IP addresses (comma or space separated, e.g. 8.8.8.8,1.1.1.1): 8.8.8.8, 1.1.1.1
   ```
   Non-interactive (CI): passing the variable skips the prompt:
   ```
   ansible-playbook site.yml -e "dns_forwarders=8.8.8.8,1.1.1.1"
   ```

## What gets configured

```
options {
    recursion yes;
    allow-query     { trusted; };
    allow-recursion { trusted; };
    forward only;
    forwarders { <your forwarders>; };
    dnssec-validation auto;
    querylog yes;
    dnstap { client response; };
    dnstap-output unix "/run/dnstap/dnstap.sock";
    ...
};
```

`forward only` means BIND never falls back to the root servers: if every forwarder
is unreachable, queries fail (SERVFAIL) rather than being resolved directly.

The playbook:
- validates every forwarder is a valid IPv4/IPv6 address before touching the host,
- validates rendered configs (`named-checkconf`, `vector validate`, `rsyslogd -N1`) so a bad
  config is never written, and keeps a backup of the old BIND/Vector config,
- opens DNS in firewalld/ufw when they are active (`bind_manage_firewall`),
- finishes by resolving `example.com` through the new server, checking the transaction appears
  in the DNS log, and checking the Splunk collector is reachable (`bind_verify`).

## DNS logging (query + response -> Splunk)

```
            dnstap (unix socket)         JSON lines                     TCP 514, disk queue
BIND ─────────────────────────► Vector ────────────► /var/log/dnstap/ ──► rsyslog ──────────────► common.syslog.splunk.prod
  │  syslog (errors, security)                                              ▲
  └─────────────────────────────────────────────────────────────────────────┘
```

BIND has no text log for responses, so responses come from **dnstap**, BIND's binary
query/response stream. [Vector](https://vector.dev) decodes it into one JSON line per
DNS transaction, and rsyslog tails those files and forwards them to Splunk.

Example event (syslog tag `bind-dnstap`, facility `local6`):

```json
{"time":"2026-12-14T10:15:02.123Z","dns_server":"dns1","event":"ClientResponse",
 "client_ip":"10.20.30.40","client_port":53211,"transport":"UDP",
 "query":"example.com.","query_type":"A","rcode":"NoError",
 "answers":[{"domainName":"example.com.","recordType":"A","rData":"93.184.215.14","ttl":300,"class":"IN"}]}
```

What gets sent to Splunk:

| Syslog tag | Content |
|---|---|
| `bind-dnstap` | Client IP/port, query name/type, rcode, answer records: one JSON object per response |
| `named` | BIND operational, security and query-error messages |
| `bind-querylog` | BIND's native text query log. **Off by default** (`bind_querylog_forward`) because it duplicates dnstap |

Encryption: by default logs go over plain TCP 514. To use TLS (TCP 6514, RFC 5425), set
in `group_vars`:
```yaml
dns_syslog_tls: true
dns_syslog_tls_ca_src: files/splunk-syslog-ca.pem   # CA that signed the collector's cert
```
The collector's certificate must be issued to `common.syslog.splunk.prod`
(`dns_syslog_tls_permitted_peer`), since rsyslog verifies the name.

Reliability:
- rsyslog uses a **disk-assisted queue** (`dns_syslog_queue_max_disk`, default 2 GB): if the
  collector is down, logs are held locally and sent when it is back; the queue survives restarts.
- Local copies are kept: JSON in `/var/log/dnstap/` (`dns_log_retention_days`, default 7) and
  BIND's text query log and query errors in `/var/log/named/` (size-rotated by BIND).
- Events are capped at `dns_max_answers` (20) answer records and rsyslog's message size is
  raised to 64k, so large responses are not silently truncated; capped events carry
  `"records_truncated": true`.
- If Vector stops, BIND keeps answering queries. dnstap is best-effort, so frames are dropped
  until Vector reconnects, and the native query log still records the queries.

Splunk side: the payload after the RFC 5424 header is JSON. Give the `bind-dnstap` events a
sourcetype with `KV_MODE = json` (or indexed extractions) so the fields are searchable.

Prerequisites / notes:
- BIND must be built with dnstap; the playbook checks `named -V` and stops if it isn't.
- Vector is installed from `apt.vector.dev` / `yum.vector.dev` by default. Set
  `vector_apt_repo` / `vector_yum_baseurl` / `vector_gpg_key_url` to your internal mirror,
  or `vector_manage_repo: false` if the repo is already configured.
- SELinux (RHEL) stays enforcing: a small policy module (`files/bind_dnstap.te`) lets named
  write to Vector's socket. On Ubuntu an AppArmor local override does the same.
- Volume: roughly one event of a few hundred bytes per DNS response. Size the Splunk licence
  and `dns_syslog_queue_max_disk` for your query rate.

## Variables (`roles/bind_forwarder/defaults/main.yml`)

| Variable | Default | Purpose |
|---|---|---|
| `bind_allowed_clients` | *(required)* | Who may query the server, e.g. `[localhost, 10.0.0.0/8]`. `any` is refused. |
| `bind_dnssec_validation` | `auto` | Set `no` if your forwarders strip DNSSEC records. |
| `bind_listen_ipv4` / `bind_listen_ipv6` | `[any]` | Listen addresses. |
| `bind_manage_firewall` | `true` | Open port 53 in firewalld/ufw. |
| `bind_verify` / `bind_test_domain` | `true` / `example.com` | Post-deploy test query (also checks it was logged). |
| `dns_syslog_target` | `common.syslog.splunk.prod` | Splunk syslog collector. |
| `dns_syslog_port` / `dns_syslog_protocol` | `514` (`6514` with TLS) / `tcp` | Collector port and protocol. |
| `dns_syslog_tls` | `false` | Encrypt forwarding with TLS. |
| `dns_syslog_tls_ca_file` / `dns_syslog_tls_ca_src` | `/etc/pki/rsyslog/dns-syslog-ca.pem` / `""` | CA path on the server / file on the controller to copy there. |
| `dns_max_answers` | `20` | Max answer records per logged event. |
| `dns_syslog_queue_max_disk` | `2g` | Max disk buffer while the collector is unreachable. |
| `dns_syslog_facility` | `local6` | Facility for the dnstap / querylog events. |
| `bind_dnstap_types` | `client response` | `client` = queries **and** responses (about 2x volume). |
| `bind_querylog_forward` | `false` | Also send BIND's native text query log to Splunk. |
| `dns_log_retention_days` | `7` | Local retention of the JSON logs. |

## CI

Every pull request runs `.github/workflows/ci.yml`:
- **lint**: `ansible-playbook --syntax-check` and `ansible-lint`.
- **deploy-test**: runs the real playbook on fresh Ubuntu 22.04 and 24.04 runners, checks a
  lookup works and appears in the dnstap JSON log, then runs it again and requires
  `changed=0` (idempotence). Results are attached as annotations on the PR's Checks tab.

Not covered by CI: RHEL (ISC COPR packages, SELinux), Debian, and delivery to Splunk
(not reachable from GitHub).
Test those on a lab VM before production.
