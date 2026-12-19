"""Postgres engine that reads temporary credentials from a file.

The OpenBao Agent rewrites the file when the credentials change, so we read it
for every new connection, not only when Django starts.
"""
import os

from django.db.backends.postgresql import base


class DatabaseWrapper(base.DatabaseWrapper):
    def get_connection_params(self):
        params = super().get_connection_params()
        with open(os.environ['DATABASE_CREDS_FILE'], encoding='utf-8') as creds_file:
            creds = dict(line.strip().split('=', 1) for line in creds_file if '=' in line)
        params['user'] = creds['username']
        params['password'] = creds['password']
        return params

