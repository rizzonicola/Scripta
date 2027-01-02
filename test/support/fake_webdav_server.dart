import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Server WebDAV finto STATEFUL (design §11): stato in memoria con
/// PROPFIND/GET/PUT/DELETE/MKCOL/MOVE/OPTIONS, ETag veri e
/// precondizioni, non risposte canned. Usabile da tutti i test WebDAV.
///
/// Il percorso base atteso è quello con cui si costruisce il client;
/// lo stato è indicizzato dai segmenti decodificati completi.
class FakeWebDavServer {
  FakeWebDavServer({
    this.username = 'user',
    this.password = 'app-password',
    this.requireAuth = true,
    this.honorPreconditions = true,
    this.weakETags = false,
    this.unquotedPropfindETags = false,
    this.quotaUsedBytes,
    this.quotaAvailableBytes,
    this.maxPutBytes,
  });

  final String username;
  final String password;
  final bool requireAuth;

  /// False simula un server che ignora If-Match/If-None-Match (§10).
  final bool honorPreconditions;
  final bool weakETags;

  /// True simula WsgiDAV/mod_dav: `DAV:getetag` nel PROPFIND senza
  /// virgolette (`etag-1`, debole `W/etag-1`), header `ETag` invece
  /// virgolettato come da RFC. È la forma che rompeva il secondo
  /// sync: il fake di default emetteva getetag virgolettato e il
  /// mismatch non emergeva mai.
  final bool unquotedPropfindETags;
  final int? quotaUsedBytes;
  final int? quotaAvailableBytes;

  /// Oltre questa dimensione il PUT risponde 413.
  final int? maxPutBytes;

  final Map<String, _Node> _nodes = {'': _Node.collection()};
  int _etagCounter = 0;

  /// Richieste viste, per asserzioni (metodo + path, mai credenziali).
  final List<
    ({
      String method,
      String path,
      Map<String, String> headers,
      int? contentLength,
    })
  >
  requests = [];

  /// Override per iniezione errori: se restituisce non-null, quella
  /// risposta vince sul comportamento normale.
  http.Response? Function(http.BaseRequest request)? intercept;

  http.Client get client => MockClient(_handle);

  // --- Manipolazione diretta dello stato (setup/assert) -------------------

  void seedFile(List<String> segments, List<int> bytes) {
    _ensureParents(segments);
    _nodes[_key(segments)] = _Node.file(bytes, _nextETag());
  }

  void seedCollection(List<String> segments) {
    _ensureParents(segments);
    _nodes[_key(segments)] = _Node.collection();
  }

  /// Rimuove un nodo (e, con [tree], tutto il sottoalbero): simula
  /// manifest/cartella spariti lato server (ripristino da backup).
  void removePath(List<String> segments, {bool tree = false}) {
    final key = _key(segments);
    _nodes.remove(key);
    if (tree) {
      _nodes.removeWhere((k, _) => k.startsWith('$key/'));
    }
  }

  List<int>? fileBytes(List<String> segments) => _nodes[_key(segments)]?.bytes;

  bool exists(List<String> segments) => _nodes.containsKey(_key(segments));

  List<String> get allPaths => _nodes.keys.toList()..sort();

  String _key(List<String> segments) => segments.join('/');

  void _ensureParents(List<String> segments) {
    for (var i = 1; i < segments.length; i++) {
      _nodes.putIfAbsent(
        _key(segments.sublist(0, i)),
        () => _Node.collection(),
      );
    }
  }

  /// Forma getetag PROPFIND: canonica di default, senza virgolette
  /// (prefisso debole conservato) con [unquotedPropfindETags].
  String _propfindETag(String etag) {
    if (!unquotedPropfindETags) return etag;
    final weak = etag.startsWith('W/');
    final quoted = weak ? etag.substring(2) : etag;
    final opaque = quoted.substring(1, quoted.length - 1);
    return weak ? 'W/$opaque' : opaque;
  }

  String _nextETag() {
    final tag = '"etag-${++_etagCounter}"';
    return weakETags ? 'W/$tag' : tag;
  }

  // --- Handler ---------------------------------------------------------------

  Future<http.Response> _handle(http.BaseRequest request) async {
    final body = request is http.Request
        ? request.bodyBytes
        : await (request as http.StreamedRequest).finalize().toBytes();
    requests.add((
      method: request.method,
      path: request.url.path,
      headers: Map.of(request.headers),
      contentLength: request.contentLength,
    ));
    final override = intercept?.call(request);
    if (override != null) return override;

    if (requireAuth) {
      final expected =
          'Basic ${base64Encode(utf8.encode('$username:$password'))}';
      if (request.headers['authorization'] != expected) {
        return http.Response(
          '',
          401,
          headers: {'www-authenticate': 'Basic realm="dav"'},
        );
      }
    }

    final segments = request.url.pathSegments
        .where((s) => s.isNotEmpty)
        .toList();
    return switch (request.method) {
      'OPTIONS' => http.Response(
        '',
        200,
        headers: {
          'dav': '1, 2, 3',
          'allow': 'OPTIONS, PROPFIND, GET, PUT, DELETE, MKCOL, MOVE',
        },
      ),
      'PROPFIND' => _propfind(request, segments),
      'GET' => _get(request, segments),
      'PUT' => _put(request, segments, body),
      'DELETE' => _delete(request, segments),
      'MKCOL' => _mkcol(segments),
      'MOVE' => _move(request, segments),
      _ => http.Response('', 405),
    };
  }

  bool _preconditionFails(http.BaseRequest request, _Node? node) {
    if (!honorPreconditions) return false;
    final ifMatch = request.headers['if-match'];
    if (ifMatch != null && (node == null || node.etag != ifMatch)) {
      return true;
    }
    final ifNoneMatch = request.headers['if-none-match'];
    if (ifNoneMatch == '*' && node != null && !node.isCollection) return true;
    return false;
  }

  http.Response _propfind(http.BaseRequest request, List<String> segments) {
    final node = _nodes[_key(segments)];
    if (node == null) return http.Response('', 404);
    final depth = request.headers['depth'] ?? '0';
    final targets = <List<String>>[segments];
    if (depth == '1' && node.isCollection) {
      final prefix = segments.isEmpty ? '' : '${_key(segments)}/';
      for (final key in _nodes.keys) {
        if (key == _key(segments)) continue;
        if (!key.startsWith(prefix)) continue;
        final rest = key.substring(prefix.length);
        if (rest.isNotEmpty && !rest.contains('/')) {
          targets.add(key.split('/'));
        }
      }
    }
    targets.sort((a, b) => _key(a).compareTo(_key(b)));
    final buffer = StringBuffer(
      '<?xml version="1.0" encoding="utf-8"?>'
      '<d:multistatus xmlns:d="DAV:">',
    );
    for (final target in targets) {
      final entry = _nodes[_key(target)]!;
      final href =
          '/${target.map(Uri.encodeComponent).join('/')}'
          '${entry.isCollection ? '/' : ''}';
      buffer.write('<d:response><d:href>$href</d:href>');
      buffer.write('<d:propstat><d:prop>');
      buffer.write(
        entry.isCollection
            ? '<d:resourcetype><d:collection/></d:resourcetype>'
            : '<d:resourcetype/>',
      );
      if (entry.etag != null) {
        buffer.write('<d:getetag>${_propfindETag(entry.etag!)}</d:getetag>');
      }
      if (!entry.isCollection) {
        buffer.write(
          '<d:getcontentlength>${entry.bytes!.length}</d:getcontentlength>',
        );
      }
      buffer.write(
        '<d:getlastmodified>Wed, 01 Jan 2027 00:00:00 GMT</d:getlastmodified>',
      );
      if (quotaUsedBytes != null) {
        buffer.write(
          '<d:quota-used-bytes>$quotaUsedBytes</d:quota-used-bytes>',
        );
      }
      if (quotaAvailableBytes != null) {
        buffer.write(
          '<d:quota-available-bytes>$quotaAvailableBytes</d:quota-available-bytes>',
        );
      }
      buffer.write(
        '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>',
      );
      buffer.write('</d:response>');
    }
    buffer.write('</d:multistatus>');
    return http.Response(
      buffer.toString(),
      207,
      headers: {'content-type': 'application/xml; charset=utf-8'},
    );
  }

  http.Response _get(http.BaseRequest request, List<String> segments) {
    final node = _nodes[_key(segments)];
    if (node == null || node.isCollection) return http.Response('', 404);
    final ifNoneMatch = request.headers['if-none-match'];
    if (honorPreconditions && ifNoneMatch != null && ifNoneMatch == node.etag) {
      return http.Response('', 304, headers: {'etag': node.etag!});
    }
    return http.Response.bytes(
      node.bytes!,
      200,
      headers: {'etag': node.etag!, 'content-type': 'application/octet-stream'},
    );
  }

  http.Response _put(
    http.BaseRequest request,
    List<String> segments,
    List<int> body,
  ) {
    if (segments.isEmpty) return http.Response('', 405);
    final parent = _nodes[_key(segments.sublist(0, segments.length - 1))];
    if (parent == null || !parent.isCollection) {
      return http.Response('', 409);
    }
    if (maxPutBytes != null && body.length > maxPutBytes!) {
      return http.Response('', 413);
    }
    final existing = _nodes[_key(segments)];
    if (_preconditionFails(request, existing)) {
      return http.Response('', 412);
    }
    final created = existing == null;
    final node = _Node.file(List.of(body), _nextETag());
    _nodes[_key(segments)] = node;
    return http.Response(
      '',
      created ? 201 : 204,
      headers: {'etag': node.etag!},
    );
  }

  http.Response _delete(http.BaseRequest request, List<String> segments) {
    final node = _nodes[_key(segments)];
    if (node == null) return http.Response('', 404);
    if (_preconditionFails(request, node)) return http.Response('', 412);
    final prefix = '${_key(segments)}/';
    _nodes.removeWhere(
      (key, _) => key == _key(segments) || key.startsWith(prefix),
    );
    return http.Response('', 204);
  }

  http.Response _mkcol(List<String> segments) {
    if (_nodes.containsKey(_key(segments))) return http.Response('', 405);
    final parent = segments.isEmpty
        ? null
        : _nodes[_key(segments.sublist(0, segments.length - 1))];
    if (parent == null || !parent.isCollection) {
      return http.Response('', 409);
    }
    _nodes[_key(segments)] = _Node.collection();
    return http.Response('', 201);
  }

  http.Response _move(http.BaseRequest request, List<String> segments) {
    final node = _nodes[_key(segments)];
    if (node == null) return http.Response('', 404);
    final destination = request.headers['destination'];
    if (destination == null) return http.Response('', 400);
    final destUri = Uri.tryParse(destination);
    if (destUri == null) return http.Response('', 400);
    final destSegments = destUri.pathSegments
        .where((s) => s.isNotEmpty)
        .toList();
    if (destSegments.isEmpty) return http.Response('', 403);
    final parent =
        _nodes[_key(destSegments.sublist(0, destSegments.length - 1))];
    if (parent == null || !parent.isCollection) {
      return http.Response('', 409);
    }
    final destExisting = _nodes[_key(destSegments)];
    // RFC 4918: le precondizioni su MOVE valutano la sorgente.
    if (_preconditionFails(request, node)) {
      return http.Response('', 412);
    }
    if (destExisting != null && request.headers['overwrite'] != 'T') {
      return http.Response('', 412);
    }
    final created = destExisting == null;
    // Sposta il sottoalbero.
    final sourceKey = _key(segments);
    final destKey = _key(destSegments);
    final moving = _nodes.entries
        .where((e) => e.key == sourceKey || e.key.startsWith('$sourceKey/'))
        .toList();
    _nodes.removeWhere(
      (key, _) => key == destKey || key.startsWith('$destKey/'),
    );
    for (final entry in moving) {
      _nodes.remove(entry.key);
    }
    for (final entry in moving) {
      final suffix = entry.key.substring(sourceKey.length);
      final moved = entry.value.isCollection
          ? entry.value
          : _Node.file(entry.value.bytes!, _nextETag());
      _nodes['$destKey$suffix'] = moved;
    }
    final destNode = _nodes[destKey];
    return http.Response(
      '',
      created ? 201 : 204,
      headers: {if (destNode?.etag != null) 'etag': destNode!.etag!},
    );
  }
}

class _Node {
  _Node.collection() : isCollection = true, bytes = null, etag = null;
  _Node.file(this.bytes, this.etag) : isCollection = false;

  final bool isCollection;
  final List<int>? bytes;
  final String? etag;
}
