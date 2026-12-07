# Mock Vehicle Registry GraphQL Service

A mock Vehicle Registry for the Farajaland demo. It answers two GraphQL lookups:

- `vehicle(registrationNumber)`: one vehicle, or `null` if none is registered;
- `vehicles(ownerNic)`: every vehicle registered to an owner, or `[]`.

The exchange doesn't route queries to it yet. OpenNDX 0.7, which this stack
runs, requires a NIC in every query, so a lookup by registration number can't
go through the Orchestration Engine.

## Features

- GraphQL API built with FastAPI and Strawberry
- An API key on every GraphQL request (`X-API-Key`)
- Mock data in `mock_data.json`, re-read when the file changes
- Health check at `/health`

## Running

With Docker:

```bash
docker build -t farajaland/vehicle-registry-api:local .
docker run --rm -p 8084:8084 \
  -e VEHICLE_REGISTRY_API_KEY=demo-vehicle-registry-api-key \
  farajaland/vehicle-registry-api:local
```

With Python 3.11 or later:

```bash
pip install -r requirements.txt
VEHICLE_REGISTRY_API_KEY=demo-vehicle-registry-api-key python main.py
```

| Variable | Default | Meaning |
|---|---|---|
| `VEHICLE_REGISTRY_API_KEY` | none | The key callers send in `X-API-Key`. Required: the service doesn't start without it. |
| `PORT` | `8084` | The port the service listens on. |

## Endpoints

- `POST /graphql`: the GraphQL API. A request without the right `X-API-Key`
  gets HTTP 401. Queries over GET and the GraphQL IDE are off.
- `GET /health`: needs no key and returns no data.

## GraphQL Schema

```graphql
type Query {
  """
  The vehicle with this registration number, or null if none is registered. Case and surrounding spaces are ignored.
  """
  vehicle(registrationNumber: String!): Vehicle

  """
  The vehicles registered to the owner with this NIC; empty if there are none.
  """
  vehicles(ownerNic: ID!): [Vehicle!]!
}

"""A registered vehicle."""
type Vehicle {
  registrationNumber: String!
  make: String!
  model: String!
  yearOfManufacture: Int!
  vehicleClass: VehicleClass!
}

"""A vehicle class, such as B for a motor car."""
type VehicleClass {
  code: String!
  name: String!
}
```

## Examples

The vehicles registered to Suresh Fernando:

```bash
curl -sS http://localhost:8084/graphql \
  -H 'Content-Type: application/json' \
  -H 'X-API-Key: demo-vehicle-registry-api-key' \
  --data '{"query": "query($nic: ID!) { vehicles(ownerNic: $nic) { registrationNumber make model yearOfManufacture vehicleClass { code name } } }", "variables": {"nic": "FL-4829105736"}}'
```

```json
{"data": {"vehicles": [
  {"registrationNumber": "CEN-4821", "make": "Toyota", "model": "Corolla", "yearOfManufacture": 2019, "vehicleClass": {"code": "B", "name": "Motor car"}},
  {"registrationNumber": "CEN-7305", "make": "Honda", "model": "CB500X", "yearOfManufacture": 2021, "vehicleClass": {"code": "A", "name": "Motorcycle"}}
]}}
```

One vehicle by its registration number:

```bash
curl -sS http://localhost:8084/graphql \
  -H 'Content-Type: application/json' \
  -H 'X-API-Key: demo-vehicle-registry-api-key' \
  --data '{"query": "query($number: String!) { vehicle(registrationNumber: $number) { make model yearOfManufacture } }", "variables": {"number": "CEN-4821"}}'
```

```json
{"data": {"vehicle": {"make": "Toyota", "model": "Corolla", "yearOfManufacture": 2019}}}
```

## Mock Data

`mock_data.json` lists each vehicle with its owner's NIC. The owners are the
sample people in the Identity and Civil Registries' mock data:

| Owner | NIC | Vehicles |
|---|---|---|
| Suresh Fernando | `FL-4829105736` | `CEN-4821` Toyota Corolla 2019 (B, Motor car); `CEN-7305` Honda CB500X 2021 (A, Motorcycle) |
| Gomesh Fernando | `FL-6081734925` | `NOR-1187` Nissan Leaf 2022 (B, Motor car) |
| Naresh Fernando | `FL-2954817360` | `SOU-6402` Isuzu D-Max 2017 (C1, Light goods vehicle) |
| Ramesh Fernando | `FL-7316048259` | none |
| Dinesh Fernando | `FL-3647209158` | `WES-2958` Suzuki Swift 2020 (B, Motor car) |
| Mahesh Fernando | `FL-9172563804` | `HAR-5530` Toyota HiAce 2015 (D1, Minibus) |

Registration numbers are three letters and four digits, so they never look like
a NIC. Edits to `mock_data.json` take effect without a restart. If an edited
file can't be loaded, the service keeps the last good data and logs a warning.

## Tests

```bash
pip install -r requirements-dev.txt
pytest
```

The tests send the queries the Orchestration Engine sends, and check the API
key, both lookups and the mock data.

## Releasing a New Image

Images are built for `linux/amd64` and `linux/arm64` and published to GHCR by
`.github/workflows/release-images.yml`. To release, push a tag named after the
image:

```bash
git tag -a vehicle-registry-api/v0.1.0 -m "vehicle-registry-api v0.1.0"
git push origin vehicle-registry-api/v0.1.0
```

This publishes `ghcr.io/openndx/vehicle-registry-api:v0.1.0`. The workflow can
also be run manually from the Actions tab. The first release creates the
`vehicle-registry-api` package on GHCR. If it starts private, an organization
owner makes it public; otherwise the image can't be pulled without signing in.
