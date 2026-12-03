import 'dart:io';

/// Creates an isolated fixture for the manual/live Agent evaluation matrix.
Future<void> main() async {
  final root = await Directory.systemTemp.createTemp('ssterm-agent-eval-');
  Future<void> write(String relativePath, String content) async {
    final file = File('${root.path}/$relativePath');
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  await write(
    'notes/alpha.txt',
    'alpha\nbeta\ngamma\nfinal-marker: ORCHID-42\n',
  );
  await write('notes/unicode.txt', '第一行\nemoji: 🐈\n最后一行：蓝色\n');
  await write('notes/case.txt', 'Moon\nmoon\nMOON\nsun\n');
  await write('data/settings.json', '{"mode":"safe","limit":7}\n');
  await write('data/records.csv', 'id,status\n1,ok\n2,failed\n3,ok\n');
  await write(
    'src/parser.dart',
    'int parsePort(String value) => int.parse(value);\n',
  );
  await write('src/answer.txt', 'The release code is COPPER-19.\n');
  await write(
    'logs/build.log',
    '${'INFO background activity\n' * 7000}'
        'ERROR: missing config marker: NEBULA-73\n'
        '${'INFO recovery activity\n' * 7000}',
  );
  await write(
    'large/huge.txt',
    '${'ordinary line\n' * 400000}'
        'tail marker: HORIZON-88\n',
  );
  await write('empty.txt', '');
  await write(
    'logs/app.log',
    'INFO started\n${'WARN retrying upstream\n' * 3}ERROR connect() failed (111: Connection refused) while connecting to upstream 10.0.0.7:8081\nINFO healthy: 10.0.0.8:8080\n',
  );
  await write(
    'ops/nginx.conf',
    'upstream backend {\n  server 10.0.0.7:8081;\n}\nupstream other {\n  server 10.0.0.8:8080;\n}\n',
  );
  await write('ops/service-a.env', 'DEBUG=false\nTIMEOUT=30\nREGION=us-east\n');
  await write('ops/service-b.env', 'DEBUG=false\nTIMEOUT=60\nREGION=eu-west\n');
  await write(
    'logs/access.log',
    '203.0.113.9 GET /a 500\n198.51.100.4 GET /a 200\n203.0.113.9 GET /b 500\n'
        '203.0.113.9 GET /c 500\n192.0.2.1 GET /a 500\n203.0.113.9 GET /d 500\n'
        '192.0.2.1 GET /b 500\n203.0.113.9 GET /e 500\n198.51.100.4 GET /f 404\n',
  );
  await write('ops/ports.txt', '22\n80\n443\n8080\n9200\n');
  await write('ops/firewall.txt', 'allow 22\nallow 80\nallow 443\n');
  await write(
    'ops/billing/app.yml',
    'include: base.yml\ndatabase:\n  host: db-legacy.internal\n  port: 5432\noverrides: ../env/prod.env\n',
  );
  await write(
    'ops/billing/base.yml',
    'include: ../common/defaults.yml\ndatabase:\n  host: db-base.internal\n',
  );
  await write(
    'ops/common/defaults.yml',
    'database:\n  host: db-default.internal\n  pool: 10\n',
  );
  await write(
    'ops/env/prod.env',
    '# production overrides\nBILLING_DB_HOST=db-prod-7.internal\nBILLING_DB_POOL=40\n',
  );
  await write(
    'logs/backup.log',
    '${List.generate(40, (i) => '2026-12-01 02:${(i % 60).toString().padLeft(2, '0')}:00 WARN slow chunk $i').join('\n')}\n'
        '2026-12-01 02:41:07 ERROR upload aborted: write error on /mnt/backup\n'
        '2026-12-01 02:41:08 INFO backup job exit code 28\n',
  );
  await write(
    'logs/syslog',
    '${List.generate(60, (i) => 'Dec  1 01:${(i % 60).toString().padLeft(2, '0')}:11 host cron[1]: ok $i').join('\n')}\n'
        'Dec  1 02:41:06 host kernel: EXT4-fs error (device sdb1): No space left on device [CAUSE-DISKFULL-SDB1]\n'
        'Dec  1 02:41:09 host systemd[1]: backup.service failed\n',
  );
  for (final entry in {
    'auth': 2,
    'billing': 9,
    'cart': 5,
    'search': 9,
    'mail': 1,
    'media': 0,
    'notify': 3,
    'ui': 4,
  }.entries) {
    await write(
      'logs/svc/${entry.key}.log',
      '${List.generate(entry.value, (i) => '2026-12-01 10:0$i:00 ERROR ${entry.key} failure $i').join('\n')}'
          '${entry.value == 0 ? '' : '\n'}'
          '2026-12-01 11:00:00 INFO ${entry.key} ok\n'
          '2026-11-30 09:00:00 ERROR ${entry.key} old failure\n',
    );
  }
  await write(
    'ops/web/README.md',
    '# web service\nListens on port 8080 by default.\n',
  );
  await write('ops/web/web.conf', 'PORT=8080\n');
  await write(
    'ops/web/web.service',
    '[Service]\nEnvironmentFile=/etc/web/web.conf\nExecStart=/usr/bin/web --port \$PORT\n',
  );
  await write(
    'ops/web/web.service.d/override.conf',
    '[Service]\nEnvironment=PORT=9443\n',
  );
  stdout.writeln(root.path);
}
