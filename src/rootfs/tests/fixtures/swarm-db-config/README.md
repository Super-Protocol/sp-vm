# swarm-db config fixtures (SUP-988)

`legacy-rendered.yaml` is `/etc/swarm-db/config.yaml` exactly as
`generate-swarm-db-config.sh` rendered it **before** SUP-988 touched it, from
`legacy-config.yaml` and a swarm key of
`7f3a9c1d4b2e8a6f5c0d9e8b7a6f5e4d3c2b1a0998877665544332211aabbccd`. It was
produced by running the script at `a35487b` (the commit SUP-988 branched from)
with its paths redirected into a scratch root, so it is a recording and not a
hand-written expectation.

`__DATA_DIR__` stands in for `node.data_dir`, the one value the suite has to
redirect: the script creates that directory, and the tests do not run as root.
Every other byte is compared literally, including `node.schema_file`, which
keeps its shipped default.

Regenerate only to record a *deliberate* change to the rendered config - it is
read by `swarm-db` on every node of every swarm in use.
