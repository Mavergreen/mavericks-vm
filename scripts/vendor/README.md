`mavericks_fetch.sh` is copied verbatim from Mavergreen/shipyard v1.0.997,
`scripts/mavericks_fetch.sh`, for transient download retries in the VM bootstrap
downloaders. Bootstrap cannot assume Shipyard has been installed by a consumer.

Source: https://github.com/Mavergreen/shipyard/blob/v1.0.997/scripts/mavericks_fetch.sh

Update this file from a released Shipyard version; keep the family retry policy
in Shipyard, rather than changing this copy independently. Tool SHA-256 pins and
base-recipe validation remain owned by their callers.
