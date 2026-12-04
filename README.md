# vat

Ext adapters for containers, virtual machines and cloud.

| Group | Adapters |
| --- | --- |
| Container managers | `docker`, `podman`, `nerdctl`, `apple` |
| Manager apps | `orbstack`, `rancher_desktop`, `docker_desktop` |
| Clusters and cloud | `kube`, `aws`, `gcloud` |
| Databases | `mysql`, `postgres` |

## Relationship to ext

These are [ext](https://github.com/webong/ext) packages. Each directory is one
adapter with its own `ext.json` manifest; ext installs, trusts and invokes it
through the plugin contract. Nothing here is built into ext itself. See ext's
[adapter authoring](https://github.com/webong/ext/blob/main/docs/adapter-authoring.md)
and [package sources](https://github.com/webong/ext/blob/main/docs/source-management.md)
guides.

The history of each adapter was carried over from `webong/ext` when the
adapters moved out of that repository. References like `webong/ext#123` in
older commit messages point at ext's pull requests.

## Inventory

`docker` and `podman` are also installers: they declare ext's `inventory`
operation ([ADR](https://github.com/webong/ext/blob/main/docs/adr-inventory.md))
and report, read-only and unprivileged, one scope per Docker context or Podman
connection (Podman's local engine is `default` when it has none). Images are
installations keyed by digest (`image/sha256:…`), with the repository as
package and the tag as version; containers are instances linked to their image
while the engine still lists it. An engine that does not answer within the
deadline is `unavailable`, a refused socket `permission-denied`, a missing CLI
`unsupported` (`tool_missing`), and a listing cut short or over a bound
`partial`.

Conformance tests run against the real CLIs on the machine and a stand-in for
the cases a machine cannot be put in on demand:

```sh
tests/inventory/run.sh
```

`tests/inventory/validate.py` checks a report against the contract; it is held
to the contract's fixtures, copied into `tests/inventory/fixtures/v1` from
webong/ext.
