"""The mock vehicle registrations in mock_data.json, and their GraphQL types."""

import json
import logging
import os
from dataclasses import dataclass
from pathlib import Path

import strawberry

logger = logging.getLogger(__name__)


@strawberry.type(description="A vehicle class, such as B for a motor car.")
class VehicleClass:
    code: str
    name: str


@strawberry.type(description="A registered vehicle.")
class Vehicle:
    registration_number: str
    make: str
    model: str
    year_of_manufacture: int
    vehicle_class: VehicleClass


def normalize_registration_number(value: str) -> str:
    """Registration numbers match regardless of case and surrounding spaces."""
    return value.strip().upper()


@dataclass(frozen=True)
class Registrations:
    """The vehicles, indexed by owner NIC and by registration number."""

    by_owner: dict[str, list[Vehicle]]
    by_registration_number: dict[str, Vehicle]


def parse(raw: dict) -> Registrations:
    """Builds the indexes from mock_data.json's content. A missing key, or a
    registration number used twice, raises an error."""
    by_owner: dict[str, list[Vehicle]] = {}
    by_registration_number: dict[str, Vehicle] = {}
    for record in raw["vehicles"]:
        vehicle = Vehicle(
            registration_number=record["registration_number"],
            make=record["make"],
            model=record["model"],
            year_of_manufacture=record["year_of_manufacture"],
            vehicle_class=VehicleClass(
                code=record["vehicle_class"]["code"],
                name=record["vehicle_class"]["name"],
            ),
        )
        key = normalize_registration_number(vehicle.registration_number)
        if key in by_registration_number:
            raise ValueError(f"registration number {vehicle.registration_number} is used twice")
        by_registration_number[key] = vehicle
        by_owner.setdefault(record["owner_nic"], []).append(vehicle)
    return Registrations(by_owner, by_registration_number)


class VehicleStore:
    """Serves the vehicles in a JSON file and re-reads it when it changes.

    The file is read when the store is created, so bad data stops the service
    from starting. Afterwards, a changed modification time reloads it. If the
    changed file can't be loaded, the last good data stays in use until the
    file changes again.
    """

    def __init__(self, path: Path):
        self._path = path
        self._mtime = os.stat(path).st_mtime_ns
        self._registrations = self._load()

    def _load(self) -> Registrations:
        with open(self._path, encoding="utf-8") as f:
            return parse(json.load(f))

    def _current(self) -> Registrations:
        try:
            mtime = os.stat(self._path).st_mtime_ns
        except OSError as err:
            logger.warning("Keeping the last good vehicle data: %s", err)
            return self._registrations
        if mtime != self._mtime:
            self._mtime = mtime
            try:
                self._registrations = self._load()
            except (OSError, ValueError, KeyError, TypeError) as err:
                logger.warning("Keeping the last good vehicle data: %s could not be loaded: %s", self._path, err)
        return self._registrations

    def owned_by(self, nic: str) -> list[Vehicle]:
        """The vehicles registered to the owner with this NIC, in file order."""
        return self._current().by_owner.get(nic, [])

    def get(self, registration_number: str) -> Vehicle | None:
        """The vehicle with this registration number, or None."""
        key = normalize_registration_number(registration_number)
        return self._current().by_registration_number.get(key)
