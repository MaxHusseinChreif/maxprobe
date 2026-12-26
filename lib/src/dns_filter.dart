import 'dart:io';
import 'dart:typed_data';

/// Name asked for in a DNS question, or null when the packet is malformed.
({String name, int type, int end})? readQuestion(Uint8List q) {
  final labels = <String>[];
  var i = 12;
  while (i < q.length && q[i] != 0) {
    final n = q[i];
    if (n > 63 || i + 1 + n > q.length) return null;
    labels.add(String.fromCharCodes(q, i + 1, i + 1 + n));
    i += n + 1;
  }
  if (i + 5 > q.length || labels.isEmpty) return null;
  return (
    name: labels.join('.').toLowerCase(),
    type: (q[i + 1] << 8) | q[i + 2],
    end: i + 5,
  );
}

/// Builds a reply. Names that are not allowed get "does not exist".
Uint8List buildReply(
  Uint8List q,
  int end,
  bool allowed,
  List<InternetAddress> addresses,
) {
  final b = BytesBuilder()
    ..add(q.sublist(0, 2))
    ..add([0x81, allowed ? 0x80 : 0x83, 0, 1, 0, addresses.length, 0, 0, 0, 0])
    ..add(q.sublist(12, end));
  for (final a in addresses) {
    // Lifetime 0, so the device asks again and the log shows every contact.
    b.add([0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 0, 0, 4]);
    b.add(a.rawAddress);
  }
  return b.toBytes();
}

/// Answers only for [allow] and logs every name asked. Runs until killed.
Future<void> serveDns(
  String logPath,
  Set<String> allow, {
  int port = 53,
}) async {
  final log = File(logPath);
  void write(String s) =>
      log.writeAsStringSync('$s\n', mode: FileMode.append, flush: true);
  final socket = await RawDatagramSocket.bind(
    InternetAddress.loopbackIPv4,
    port,
  );
  write('ready');
  await for (final event in socket.handleError((_) {})) {
    if (event != RawSocketEvent.read) continue;
    final d = socket.receive();
    final q = d == null ? null : readQuestion(d.data);
    if (d == null || q == null) continue;
    final ok = allow.contains(q.name);
    var ips = <InternetAddress>[];
    if (ok && q.type == 1) {
      try {
        ips = await InternetAddress.lookup(
          q.name,
          type: InternetAddressType.IPv4,
        );
      } on SocketException {
        // Logged below without an address.
      }
    }
    write('${ok ? 'ALLOW' : 'DENY'} ${q.name}');
    socket.send(
      buildReply(d.data, q.end, ok, ips.take(8).toList()),
      d.address,
      d.port,
    );
  }
}
