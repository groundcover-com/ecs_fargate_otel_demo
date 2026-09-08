"""Service topology.

One container image runs every service; SERVICE_ROLE selects which node of the
call graph this process is. Keeping the graph declarative means the trace shape
is a property of configuration rather than of branching code.

    gateway ──► orders ──┬──► inventory
                         └──► payments

A GET /checkout on the gateway therefore produces a trace three hops deep and
two wide, crossing three separate Fargate tasks.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field

DEFAULT_PORT = int(os.getenv("APP_PORT", "8000"))

# Cloud Map private DNS namespace. Each ECS service registers <role>.<namespace>
# so orders reaches inventory at http://inventory.otel-test.local:8000.
SERVICE_NAMESPACE_DNS = os.getenv("SERVICE_DISCOVERY_NAMESPACE", "otel-test.local")


@dataclass(frozen=True)
class RoleSpec:
    """What a role does and who it calls."""

    name: str
    downstreams: tuple[str, ...] = ()
    #: Simulated internal operation, rendered as a manual child span.
    work_span: str = "internal.work"
    #: Bounds of the artificial delay for the manual span, in milliseconds.
    work_delay_ms: tuple[int, int] = (10, 40)
    attributes: dict[str, str] = field(default_factory=dict)


ROLES: dict[str, RoleSpec] = {
    "gateway": RoleSpec(
        name="gateway",
        downstreams=("orders",),
        work_span="gateway.validate_request",
        work_delay_ms=(2, 10),
        attributes={"app.layer": "edge"},
    ),
    "orders": RoleSpec(
        name="orders",
        downstreams=("inventory", "payments"),
        work_span="orders.build_order",
        work_delay_ms=(5, 20),
        attributes={"app.layer": "business"},
    ),
    "inventory": RoleSpec(
        name="inventory",
        downstreams=(),
        work_span="inventory.db_query",
        work_delay_ms=(15, 60),
        attributes={"app.layer": "data", "db.system": "postgresql"},
    ),
    "payments": RoleSpec(
        name="payments",
        downstreams=(),
        work_span="payments.authorize_card",
        work_delay_ms=(25, 90),
        attributes={"app.layer": "integration", "peer.service": "card-processor"},
    ),
}


def current_role() -> RoleSpec:
    role = os.getenv("SERVICE_ROLE", "gateway")
    if role not in ROLES:
        raise SystemExit(
            f"SERVICE_ROLE={role!r} is not one of {sorted(ROLES)}"
        )
    return ROLES[role]


def downstream_url(name: str) -> str:
    """Resolve a downstream base URL.

    An explicit DOWNSTREAM_<NAME>_URL always wins, which is how docker compose
    points services at each other locally. Otherwise fall back to the Cloud Map
    DNS name that the ECS service registers.
    """
    override = os.getenv(f"DOWNSTREAM_{name.upper()}_URL")
    if override:
        return override.rstrip("/")
    return f"http://{name}.{SERVICE_NAMESPACE_DNS}:{DEFAULT_PORT}"
