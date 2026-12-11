FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

RUN groupadd -r appuser && useradd -r -g appuser -s /sbin/nologin appuser

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY main.py .
COPY vendor ./vendor
# 操作ログのディレクトリはアプリの実行ユーザーだけが読み書きできる（名前付きボリュームの初回作成時にこの所有者・権限が引き継がれる）
RUN mkdir -p /var/log/lab_portal \
    && chown appuser:appuser /var/log/lab_portal \
    && chmod 0700 /var/log/lab_portal

USER appuser
EXPOSE 8000
# プロキシの X-Forwarded-For を信用しない（管理 API の接続元判定をヘッダーでごまかせないようにする）
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000", "--no-proxy-headers"]
