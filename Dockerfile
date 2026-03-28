FROM public.ecr.aws/docker/library/python:3.12-slim
WORKDIR /app

COPY requirements.txt requirements.txt
RUN pip install --no-cache-dir -r requirements.txt
RUN pip install --no-cache-dir aws-opentelemetry-distro>=0.10.1

# AWS region
ENV AWS_REGION=us-east-1
ENV AWS_DEFAULT_REGION=us-east-1

# Bedrock Knowledge Base ID (set via Secrets Manager or env override)
ENV KNOWLEDGE_BASE_ID=""

# Signal that this is running in Docker for host binding logic
ENV DOCKER_CONTAINER=1

# Create non-root user
RUN useradd -m -u 1000 bedrock_agentcore
USER bedrock_agentcore

EXPOSE 8080
EXPOSE 8000

# Copy entire project (respecting .dockerignore)
COPY . .

CMD ["opentelemetry-instrument", "python", "-m", "travel_agent"]
