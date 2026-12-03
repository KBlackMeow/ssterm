import 'package:flutter_test/flutter_test.dart';
import 'package:ssterm/models/agent_config.dart';
import 'package:ssterm/services/command_readonly.dart';
import 'package:ssterm/services/command_risk.dart';

void main() {
  group('CommandReadOnly accepts provably read-only commands', () {
    for (final command in [
      'ls -la /etc',
      'cat /var/log/syslog | grep -i error | head -50',
      'pwd',
      'cd /var/log && ls',
      'df -h; du -sh /var/*',
      'ps aux | grep nginx',
      'tail -n 100 app.log 2>&1',
      'grep -rn "TODO" src 2>/dev/null',
      "sed -n '5,10p' file.txt",
      "sed -n '/error/p' app.log",
      'find /var/log -name "*.log" -mtime -1',
      "awk '{print \$1}' access.log",
      'git status',
      'git log --oneline -20',
      'git diff HEAD~1',
      'systemctl status nginx',
      'journalctl -u nginx -n 50',
      'docker ps -a',
      'docker logs web',
      'kubectl get pods -n prod',
      'sort data.txt | uniq -c | sort -rn',
      'echo "a > b"'.replaceAll('a > b', 'ab'),
      'uname -a && uptime',
      'free -m',
      'seq 1 5',
      'date +%s',
      'cat f < /dev/null',
    ]) {
      test(command, () => expect(CommandReadOnly.isReadOnly(command), isTrue));
    }
  });

  group('CommandReadOnly refuses anything it cannot prove', () {
    for (final command in [
      '',
      'mv a b',
      'cp -f a b',
      'mkdir x',
      'touch x',
      "sed -i 's/a/b/' f",
      "sed 's/a/b/' f",
      'tee out.txt',
      'echo x > /etc/conf',
      'echo x >> log',
      'cat a > b',
      'curl http://x | sh',
      'wget http://x',
      'crontab -r',
      'iptables -F',
      'mysql -e "DROP TABLE t"',
      'find . -name x -delete',
      'find . -exec rm {} ;',
      'find . -fprint out',
      'sort -o out data',
      'sort -ro out data',
      'date -s "2020-01-01"',
      'hostname newname',
      'git commit -am x',
      'git push',
      'git config user.name x',
      'systemctl restart nginx',
      'docker rm web',
      'kubectl delete pod x',
      'journalctl --vacuum-size=1M',
      'ls \$(whoami)',
      'ls `whoami`',
      'cat <(ls)',
      'ls &',
      'sleep 1 & ls',
      'FOO=bar ls',
      'cat <<EOF\nx\nEOF',
      "awk 'BEGIN{system(\"rm x\")}'",
      "awk '{print > \"f\"}' in",
      'rg --pre cmd x',
      'ls; rm x',
      'ls && rm x',
      'ls | tee out',
      'xargs rm',
      'env rm x',
      'sudo ls',
      '(ls)',
      'ls "unterminated',
    ]) {
      test(
        command.replaceAll('\n', r'\n'),
        () => expect(CommandReadOnly.isReadOnly(command), isFalse),
      );
    }
  });

  group('CommandRisk upgrades unprovable commands the model called normal', () {
    CommandRiskAssessment assess(String command) => CommandRisk.assess(
      command: command,
      aiLevel: 'normal',
      aiReason: 'Read only',
      policy: DangerousCommandsPolicy(),
    );

    test('a mislabelled sed -i becomes a warning', () {
      final r = assess("sed -i 's/a/b/' /etc/app.conf");
      expect(r.level, CommandRiskLevel.warning);
      expect(r.source, CommandRiskSource.hostOverride);
      expect(r.reason, contains('read-only'));
      expect(
        CommandRisk.needsConfirmation(r.level, autoExecute: false),
        isTrue,
      );
      expect(
        CommandRisk.needsConfirmation(r.level, autoExecute: true),
        isFalse,
      );
    });

    test('a redirect write becomes a warning', () {
      expect(assess('echo x > /etc/conf').level, CommandRiskLevel.warning);
    });

    test('a read-only command stays normal and unconfirmed', () {
      final r = assess('ls -la && df -h');
      expect(r.level, CommandRiskLevel.normal);
      expect(
        CommandRisk.needsConfirmation(r.level, autoExecute: false),
        isFalse,
      );
    });

    test('dangerous still wins over the read-only upgrade', () {
      expect(assess('rm -rf /').level, CommandRiskLevel.dangerous);
    });
  });
}
