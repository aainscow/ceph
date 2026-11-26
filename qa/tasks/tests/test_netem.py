import argparse
import os
import subprocess
import sys
from unittest import mock

from teuthology.orchestra.cluster import Cluster

from tasks import netem


class FakeRemote:
    def __init__(self, hostname):
        self.hostname = hostname


QA_DIR = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def test_import_alone():
    # netem builds a gevent.event.Event when it is imported
    subprocess.run([sys.executable, '-c', 'import tasks.netem'],
                   cwd=QA_DIR, check=True)


def run_task(dst_client):
    client, dst = FakeRemote('c1'), FakeRemote('c2')
    cluster = Cluster()
    cluster.add(client, ['c1.client.0'])
    cluster.add(dst, ['c2.rgw.1'])
    ctx = argparse.Namespace(cluster=cluster)
    config = {'clients': ['c1.client.0'], 'dst_client': dst_client,
              'iface': 'eth0', 'delay': '10ms'}
    with mock.patch.object(netem, 'static_delay') as static_delay, \
         mock.patch.object(netem, 'delete_dev'):
        with netem.task(ctx, config):
            pass
    static_delay.assert_called_once_with(client, dst, 'eth0', '10ms')


def test_dst_client_list():
    # as the task's docstring writes it
    run_task(['c2.rgw.1'])


def test_dst_client_str():
    run_task('c2.rgw.1')
