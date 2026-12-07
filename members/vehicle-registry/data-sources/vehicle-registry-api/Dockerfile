# Mock Vehicle Registry API: GraphQL on PORT (default 8084). It needs
# VEHICLE_REGISTRY_API_KEY, the key callers send in X-API-Key.
FROM python:3.11-slim

WORKDIR /app

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PORT=8084

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY main.py mock_data.py mock_data.json ./

# Run as a non-root user; the service only reads its files.
RUN useradd --uid 1000 --no-create-home appuser
USER appuser

# The default port; set PORT to listen on another.
EXPOSE 8084

# Health check, on the port the service listens on
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD python -c "import urllib.request; urllib.request.urlopen('http://localhost:${PORT}/health', timeout=4)" || exit 1

CMD ["python", "main.py"]
