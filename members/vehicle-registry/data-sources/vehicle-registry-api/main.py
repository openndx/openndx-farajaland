"""Mock Vehicle Registry: a GraphQL API that looks up registered vehicles by
registration number or by owner NIC. Callers send an API key in X-API-Key."""

import os
import secrets
from pathlib import Path
from typing import Annotated

import strawberry
import uvicorn
from fastapi import Depends, FastAPI, Header, HTTPException, status
from strawberry.fastapi import GraphQLRouter

from mock_data import Vehicle, VehicleStore

API_KEY_SETTING = "VEHICLE_REGISTRY_API_KEY"
DATA_PATH = Path(__file__).with_name("mock_data.json")


@strawberry.type
class Query:
    @strawberry.field(
        description="The vehicle with this registration number, or null if none is registered. "
        "Case and surrounding spaces are ignored."
    )
    def vehicle(self, info: strawberry.Info, registration_number: str) -> Vehicle | None:
        return info.context["store"].get(registration_number)

    @strawberry.field(description="The vehicles registered to the owner with this NIC; empty if there are none.")
    def vehicles(self, info: strawberry.Info, owner_nic: strawberry.ID) -> list[Vehicle]:
        return info.context["store"].owned_by(str(owner_nic))


schema = strawberry.Schema(query=Query)


def create_app(data_path: Path = DATA_PATH) -> FastAPI:
    """Builds the app. VEHICLE_REGISTRY_API_KEY must be set: every GraphQL
    request must send it in X-API-Key."""
    api_key = os.environ.get(API_KEY_SETTING, "")
    if not api_key:
        raise RuntimeError(f"Set {API_KEY_SETTING} to the API key callers send in X-API-Key")
    expected = api_key.encode()
    store = VehicleStore(data_path)

    def require_api_key(x_api_key: Annotated[str | None, Header()] = None) -> None:
        if x_api_key is None or not secrets.compare_digest(x_api_key.encode(), expected):
            raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Missing or invalid X-API-Key")

    async def get_context() -> dict:
        return {"store": store}

    app = FastAPI(title="Mock Vehicle Registry", docs_url=None, redoc_url=None, openapi_url=None)
    app.include_router(
        GraphQLRouter(schema, context_getter=get_context, graphql_ide=None, allow_queries_via_get=False),
        prefix="/graphql",
        dependencies=[Depends(require_api_key)],
    )

    # No key needed: the Docker health check calls it, and it returns no data.
    @app.get("/health")
    def health() -> dict[str, str]:
        return {"status": "healthy", "service": "vehicle-registry-api"}

    return app


if __name__ == "__main__":
    uvicorn.run(create_app(), host="0.0.0.0", port=int(os.environ.get("PORT", "8084")))
