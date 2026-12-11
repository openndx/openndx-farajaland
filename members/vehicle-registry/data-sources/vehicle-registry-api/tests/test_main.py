import json
import os
import re

import pytest
from fastapi.testclient import TestClient

import main
from mock_data import VehicleStore

API_KEY = "test-key"

SURESH = "FL-4829105736"
RAMESH = "FL-7316048259"
# The six sample people, as in the Identity and Civil Registries' mock data.
SAMPLE_NICS = {
    SURESH,
    "FL-6081734925",
    "FL-2954817360",
    RAMESH,
    "FL-3647209158",
    "FL-9172563804",
}

# The operations the Orchestration Engine sends for each lookup.
BY_OWNER = """
query Queryvehicle_registry_v1($ownerNic: ID!) {
  vehicles(ownerNic: $ownerNic) {
    registrationNumber make model yearOfManufacture vehicleClass { name code }
  }
}"""
BY_REGISTRATION_NUMBER = """
query Queryvehicle_registry_v1($registrationNumber: String!) {
  vehicle(registrationNumber: $registrationNumber) {
    registrationNumber make model yearOfManufacture vehicleClass { name code }
  }
}"""

COROLLA = {
    "registrationNumber": "CEN-4821",
    "make": "Toyota",
    "model": "Corolla",
    "yearOfManufacture": 2019,
    "vehicleClass": {"name": "Motor car", "code": "B"},
}
MOTORCYCLE = {
    "registrationNumber": "CEN-7305",
    "make": "Honda",
    "model": "CB500X",
    "yearOfManufacture": 2021,
    "vehicleClass": {"name": "Motorcycle", "code": "A"},
}


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setenv(main.API_KEY_SETTING, API_KEY)
    return TestClient(main.create_app())


def graphql(client, query, variables, api_key=API_KEY):
    headers = {} if api_key is None else {"X-API-Key": api_key}
    return client.post("/graphql", json={"query": query, "variables": variables}, headers=headers)


@pytest.mark.parametrize("api_key", [None, "wrong-key"])
def test_graphql_needs_the_api_key(client, api_key):
    response = graphql(client, BY_OWNER, {"ownerNic": SURESH}, api_key=api_key)
    assert response.status_code == 401


def test_health_needs_no_key(client):
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json()["status"] == "healthy"


@pytest.mark.parametrize("value", [None, ""])
def test_app_needs_an_api_key(monkeypatch, value):
    if value is None:
        monkeypatch.delenv(main.API_KEY_SETTING, raising=False)
    else:
        monkeypatch.setenv(main.API_KEY_SETTING, value)
    with pytest.raises(RuntimeError, match=main.API_KEY_SETTING):
        main.create_app()


def test_vehicles_lists_everything_the_owner_has(client):
    response = graphql(client, BY_OWNER, {"ownerNic": SURESH})
    assert response.status_code == 200
    assert response.json() == {"data": {"vehicles": [COROLLA, MOTORCYCLE]}}


@pytest.mark.parametrize("nic", [RAMESH, "FL-0000000000"])
def test_vehicles_is_empty_for_an_owner_with_none(client, nic):
    response = graphql(client, BY_OWNER, {"ownerNic": nic})
    assert response.json() == {"data": {"vehicles": []}}


def test_owner_nic_is_an_id(client):
    # The exchange maps its String! nic to ID!, so its argMapping needs targetArgType: "ID!".
    query = BY_OWNER.replace("$ownerNic: ID!", "$ownerNic: String!")
    errors = graphql(client, query, {"ownerNic": SURESH}).json()["errors"]
    assert "ID!" in errors[0]["message"]


@pytest.mark.parametrize("number", ["CEN-4821", " cen-4821 "])
def test_vehicle_finds_one_by_registration_number(client, number):
    response = graphql(client, BY_REGISTRATION_NUMBER, {"registrationNumber": number})
    assert response.json() == {"data": {"vehicle": COROLLA}}


def test_vehicle_is_null_for_an_unknown_registration_number(client):
    response = graphql(client, BY_REGISTRATION_NUMBER, {"registrationNumber": "ABC-0000"})
    assert response.json() == {"data": {"vehicle": None}}


def test_mock_data_is_consistent():
    VehicleStore(main.DATA_PATH)  # every record loads
    records = json.loads(main.DATA_PATH.read_text(encoding="utf-8"))["vehicles"]
    numbers = [r["registration_number"] for r in records]
    assert len(numbers) == len(set(numbers)), "registration numbers must be unique"
    for number in numbers:
        # Three letters and four digits, so a number never looks like a NIC.
        assert re.fullmatch(r"[A-Z]{3}-[0-9]{4}", number), number
    owners = {r["owner_nic"] for r in records}
    assert owners <= SAMPLE_NICS, owners - SAMPLE_NICS
    assert sum(r["owner_nic"] == SURESH for r in records) >= 2, "Suresh shows the list case"
    assert SAMPLE_NICS - owners, "someone should own no vehicle, for the empty case"


def write(path, vehicles, mtime_ns):
    path.write_text(json.dumps({"vehicles": vehicles}), encoding="utf-8")
    os.utime(path, ns=(mtime_ns, mtime_ns))


def record(number, make):
    return {
        "registration_number": number,
        "owner_nic": SURESH,
        "make": make,
        "model": "Model",
        "year_of_manufacture": 2020,
        "vehicle_class": {"code": "B", "name": "Motor car"},
    }


def test_store_reloads_a_changed_file_and_keeps_the_last_good_data(tmp_path):
    path = tmp_path / "mock_data.json"
    write(path, [record("ONE-0001", "Toyota")], 1_000_000_000)
    store = VehicleStore(path)
    assert store.get("ONE-0001").make == "Toyota"

    write(path, [record("ONE-0001", "Honda")], 2_000_000_000)
    assert store.get("ONE-0001").make == "Honda"

    path.write_text("{ not json", encoding="utf-8")
    os.utime(path, ns=(3_000_000_000, 3_000_000_000))
    assert store.get("ONE-0001").make == "Honda"
    assert [v.make for v in store.owned_by(SURESH)] == ["Honda"]
