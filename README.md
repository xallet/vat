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
