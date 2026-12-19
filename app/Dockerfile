FROM python:3.12-slim-bookworm

RUN useradd --create-home --uid 10001 --shell /usr/sbin/nologin appuser

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY search_demo/ ./search_demo/

ENV PYTHONUNBUFFERED=1 \
    PYTHONPATH=/app \
    HTTP_PORT=8080 \
    TRAFFIC_CONFIG_PATH=/config/traffic/mode

USER appuser

EXPOSE 8080

CMD ["python", "-m", "search_demo.main"]