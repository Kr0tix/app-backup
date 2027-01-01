# One image for the made-up panel and the made-up subscription page. VERSION plays the release number
FROM python:3.13-alpine
COPY service.py /service.py
ARG VERSION
RUN echo "$VERSION" > /version
ENTRYPOINT ["python3", "-u", "/service.py"]
STOPSIGNAL SIGKILL
