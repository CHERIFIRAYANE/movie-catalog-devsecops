FROM python:3.13-slim-trixie AS builder

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    VIRTUAL_ENV=/opt/venv \
    PATH="/opt/venv/bin:$PATH"

# DONT WRITE BYTE CODE : do not write pycashe files to disc (not needed in production)
# \ is just the symbol of continuation in bash
# Unbuffered : buffering means that the output of the program is not written to the terminal immediately, but is instead stored in a buffer and written in larger chunks. This can improve performance, but it can also make it difficult to debug programs that produce output, because you may not see the output until the buffer is flushed. Setting PYTHONUNBUFFERED=1 disables buffering, so that output is written to the terminal immediately.
# PIP NO_CACHE_DIR=1 : This environment variable tells pip to not use the cache directory when installing packages. This can be useful in situations where you want to ensure that you're always installing the latest version of a package, or if you want to avoid using disk space for caching packages.
# VIRTUAL_ENV=/opt/venv : This environment variable specifies the location of the virtual environment that will be created for the application. A virtual environment is a self-contained Python environment that allows you to install packages and dependencies without affecting the system-wide Python installation.
#/opt/venv/bin:$PATH : This environment variable adds the bin directory of the virtual environment to the system PATH, so that the Python interpreter and any installed packages can be accessed from anywhere in the system.
# note: the bin directory is a linux convention for storing executable files. In a virtual environment, the bin directory contains the Python interpreter and any installed packages, so adding it to the PATH allows you to run Python and its packages without having to specify the full path to the executable.


WORKDIR /build 
#working directory, called build 


# Build dependencies are needed for packages such as psycopg.
# pyscopg is a PostgreSQL adapter for Python. It allows Python code to interact with a PostgreSQL database, enabling developers to perform database operations such as querying, inserting, updating, and deleting data from within their Python applications.
# --no-install-recommends : just install the packange and not any other recommended packages
# -y : auto answer yes to any prompts that come during the installation process.
# gcc : GNU compiler collection, set of compilers for various programming languages
# librps-dev: PostgreSQL client library and headers, needed to build psycopg2 from source
#python -m venv "$VIRTUAL_ENV" : This command creates a new virtual environment in the directory specified by the VIRTUAL_ENV var
# rm -rf /var/lib/apt/lists/* : a package list is a file that contains information about the packages that are available for installation on a system. When you run apt-get update, it downloads the latest package lists from the repositories and stores them in /var/lib/apt/lists/. The rm -rf /var/lib/apt/lists/* command is used to remove these package lists after the installation of packages is complete. This is done to reduce the size of the Docker image and to prevent any potential security vulnerabilities that may arise from having outdated package lists on the system.
RUN apt-get update \
    && apt-get install --no-install-recommends -y \
        gcc \
        libpq-dev \
    && python -m venv "$VIRTUAL_ENV" \
    && rm -rf /var/lib/apt/lists/*


#copy requirements.txt to the working dir

COPY requirements.txt .

#install the req

RUN pip install --upgrade pip \
    && pip install -r requirements.txt \
    && pip uninstall -y setuptools \
    && python -m pip uninstall -y pip 
    





FROM python:3.13-slim-trixie AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    VIRTUAL_ENV=/opt/venv \
    PATH="/opt/venv/bin:$PATH"

WORKDIR /app

# here we install libpq5, which is the PostgreSQL runtime library. This library is needed for the application to connect to a PostgreSQL database at runtime. The libpq-dev package, which was installed in the builder stage, is not needed at runtime, so we don't include it in this stage. This helps to keep the final image smaller and more secure.
# groupadd --system app : This command creates a new system group called app. A system group is a group that is used by the operating system for managing system resources, rather than for user management.
# useradd --system --gid app --home-dir /app --shell /usr/sbin/nologin app : This command creates a new system user called app, which is added to the app group. The --home-dir option specifies the home directory for the user, which is set to /app. The --shell option specifies the shell that the user will use, which is set to /usr/sbin/nologin. This means that the user will not be able to log in to the system, which is a security measure to prevent unauthorized access. The app user will be used to run the application in the container, which helps to improve security by limiting the permissions of the application

# Only the PostgreSQL runtime library is needed here.
# apt-get upgrade: install Debian security fixes released after the base image was built
RUN apt-get update \
    && apt-get upgrade -y \
    && apt-get install --no-install-recommends -y libpq5 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --system --gid 10001 app \
    && useradd --system \
        --uid 10001 \
        --gid 10001 \
        --home-dir /app \
        --shell /usr/sbin/nologin \
        app
#kubernetes needs a numerical ID to verify that privleges of the container are not escalated. here we have created the user and group with the same ID, so that the container can run as a non-root user with limited privileges. This is a security best practice, as it helps to prevent unauthorized access and limit the impact of any potential security vulnerabilities in the application.

# copying the virtual environment from the builder stage to the runtime stage. This allows us to use the same Python environment and installed packages in the final image, without having to reinstall them. This helps to reduce the size of the final image and improve build times.

COPY --from=builder /opt/venv /opt/venv


# runtime stage: only the base Python's copy is left to remove here
# setuptools/wheel are packaging tools: not needed at runtime (pip show: Required-by is empty), also trivy flaged that pip itself uses an old vulnerable version of seteup tools, since it's only used in teh build stage, it's not needed in the final image.
RUN /usr/local/bin/python -m pip uninstall -y setuptools wheel pip 

# --chown=app:app: This option sets the ownership of the copied files to the app user and group. This is important for security reasons, as it ensures that the application runs with limited permissions and cannot modify system files or access sensitive data. By setting the ownership of the files to the app user and group, we can ensure that the application only has access to the files it needs to run, and cannot make any changes to the system outside of its designated environment.
# . . : This specifies the source and destination of the copy operation. The first . refers to the current directory in the build context (i.e., the directory containing the Dockerfile), and the second . refers to the current working directory in the container (i.e., /app). This means that all files and directories in the build context will be copied to the /app directory in the container.

COPY --chown=app:app . .

# Optional: collect Django static files during image construction
RUN SECRET_KEY=build-only DATABASE_PASSWORD=build-only python manage.py collectstatic --noinput

USER 10001:10001

# the container will listen on port 8000 for incoming HTTP requests. This is the default port used by Django's development server, and it is also commonly used for production deployments of Django applications. By exposing this port, we allow external clients to connect to the application and send requests to it.

EXPOSE 8000

STOPSIGNAL SIGTERM

# the cmd instruction are as follows: 
    # gunicorn : This is the command to start the Gunicorn server, which is a Python WSGI HTTP server for running web applications.
    # --bind: This option specifies the address and port that the server should listen on. In this case, it is set to 0.0.0.0:8000.
    # --workers: This option specifies the number of worker processes that Gunicorn should spawn to handle incoming requests. In this case, it is set to 2.
    # --timeout: This option specifies the maximum amount of time (in seconds) that a worker process can take to handle a request before it is terminated
    # --access-logfile: This option specifies the file where Gunicorn should write access logs. In this case, it is set to -, which means that access logs will be written to standard output (stdout).
    # config.wsgi:application: This specifies the WSGI application that Gunicorn should use to handle incoming requests. In this case, it is set to config.wsgi:application, which means that Gunicorn will use the WSGI application defined in the config/wsgi.py file of the Django project.
    # a wsgi application is a Python callable that takes a request and returns a response. It is the standard interface between web servers and Python web applications, and it allows developers to write web applications that can run on any WSGI-compliant server.: WSGI stands for Web Server Gateway Interface, and it is a specification that defines how web servers should communicate with Python web applications. It provides a standard interface for web servers to pass requests to Python applications and receive responses back. This allows developers to write web applications that can run on any WSGI-compliant server, without having to worry about the specifics of the server implementation.
    # --no-control-socket: gunicorn 27+ opens an admin socket in $HOME; we don't use it, and the root filesystem is read-only in Kubernetes
CMD ["gunicorn","--no-control-socket", "--bind", "0.0.0.0:8000", "--workers", "2", "--timeout", "120", "--access-logfile", "-", "--error-logfile", "-", "config.wsgi:application"]