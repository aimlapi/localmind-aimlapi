import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localmind/core/models/enums.dart';
import 'package:localmind/core/storage/entities.dart';
import 'package:localmind/features/chat/data/chat_service.dart';
import 'package:localmind/features/chat/data/tools/adapters/openai_tool_adapter.dart';
import 'package:localmind/features/servers/data/models/server.dart';
import 'package:localmind/features/servers/data/server_api_service.dart';

Server _aimlapiServer({String host = '', String? apiKey = 'test-key'}) {
  return Server(
    id: 'aimlapi-1',
    name: 'AI/ML API',
    type: ServerType.aimlapi,
    host: host,
    port: 443,
    apiKey: apiKey,
    createdAt: DateTime.utc(2026),
    lastConnectedAt: DateTime.utc(2026),
  );
}

class _RecordingInterceptor extends Interceptor {
  _RecordingInterceptor(this.data);

  final dynamic data;
  final List<RequestOptions> requests = [];

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    requests.add(options);
    handler.resolve(
      Response(requestOptions: options, statusCode: 200, data: data),
    );
  }
}

/// Sends requests for `api.aimlapi.com` to a local server instead, keeping
/// every header, so redirects can be exercised with the real HTTP client.
class _LocalRewriteInterceptor extends Interceptor {
  _LocalRewriteInterceptor(this.port);

  final int port;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    if (options.uri.host == 'api.aimlapi.com') {
      final local = options.uri.replace(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
      );
      options.path = local.toString();
    }
    handler.next(options);
  }
}

const _catalog = {
  'object': 'list',
  'data': [
    {
      'id': 'openai/gpt-4o-mini',
      'type': 'openai/chat-completions',
      'info': {'name': 'GPT-4o mini', 'contextLength': 128000},
      'modalities': {
        'input': ['text', 'image'],
        'output': ['text'],
      },
      'capabilities': ['streaming', 'tools', 'vision'],
    },
    {
      'id': 'deepseek/deepseek-r1',
      'type': 'openai/chat-completions',
      'info': {'name': 'DeepSeek R1', 'contextLength': '64000'},
      'capabilities': ['reasoning', 'streaming'],
    },
    {
      'id': 'flux/schnell',
      'type': 'openai/image-generations',
      'info': {'name': 'FLUX.1 schnell'},
    },
    {
      'id': 'openai/gpt-4o-mini',
      'type': 'openai/responses/submit',
      'info': {'name': 'GPT-4o mini (Responses)'},
    },
    {
      'id': 'claude-sonnet',
      'type': 'anthropic/messages',
      'info': {'name': 'Claude Sonnet'},
    },
  ],
};

void main() {
  group('ServerType.aimlapi', () {
    test('is appended so stored type indexes do not shift', () {
      expect(ServerType.aimlapi, ServerType.values.last);
      expect(ServerType.stableDiffusion.index, 8);
      expect(ServerType.aimlapi.index, 9);
    });

    test('keeps its saved type even with a leftover host', () {
      expect(
        ServerEntity.resolveServerType(
          typeIndex: ServerType.aimlapi.index,
          id: 'aimlapi-1',
          name: 'AI/ML API',
          host: 'https://ollama.com',
          port: 443,
        ),
        ServerType.aimlapi,
      );

      final loaded = ServerEntity.fromDomain(
        _aimlapiServer(host: 'https://ollama.com'),
      ).toDomain();
      expect(loaded.type, ServerType.aimlapi);
      expect(
        loaded.modelsEndpoint,
        'https://api.aimlapi.com/v1/models?include=all',
      );
    });

    test('uses the OpenAI chat service and tool adapter', () {
      expect(
        createAdapterForServerType(ServerType.aimlapi),
        isA<OpenAiToolAdapter>(),
      );
      expect(
        ChatService.forServer(ServerType.aimlapi, Dio()),
        isA<OpenAICompatibleChatService>(),
      );
    });
  });

  group('AI/ML API endpoints', () {
    test('always target api.aimlapi.com, whatever host is stored', () {
      for (final host in ['', 'https://evil.example.com', 'localhost:1234']) {
        final server = _aimlapiServer(host: host);
        expect(server.baseUrl, 'https://api.aimlapi.com/v1');
        expect(
          server.chatEndpoint,
          'https://api.aimlapi.com/v1/chat/completions',
        );
        expect(
          server.modelsEndpoint,
          'https://api.aimlapi.com/v1/models?include=all',
        );
        expect(server.displayAddress, 'api.aimlapi.com');
      }
    });

    test(
      'connection check needs a key and sends it only to api.aimlapi.com',
      () async {
        final interceptor = _RecordingInterceptor(_catalog);
        final service = ServerApiService(Dio()..interceptors.add(interceptor));

        expect(
          await service.testConnection(_aimlapiServer(apiKey: '')),
          isFalse,
        );
        expect(interceptor.requests, isEmpty);

        expect(await service.testConnection(_aimlapiServer()), isTrue);
        expect(interceptor.requests, isNotEmpty);
        for (final request in interceptor.requests) {
          expect(request.uri.scheme, 'https');
          expect(request.uri.host, 'api.aimlapi.com');
          expect(request.headers['Authorization'], 'Bearer test-key');
        }
      },
    );

    test('the key does not follow a redirect to another host', () async {
      final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await target.close(force: true);
        await origin.close(force: true);
      });

      String? forwardedAuth = 'not reached';
      target.listen((request) async {
        forwardedAuth = request.headers.value('authorization');
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"object":"list","data":[]}');
        await request.response.close();
      });
      origin.listen((request) async {
        // Same port family, different host name: a cross-origin redirect.
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'http://localhost:${target.port}/v1/models',
        );
        await request.response.close();
      });

      final dio = Dio()
        ..interceptors.add(_LocalRewriteInterceptor(origin.port));
      final service = ServerApiService(dio);

      await service.fetchModels(_aimlapiServer());

      expect(forwardedAuth, isNull);
    });
  });

  group('AI/ML API model parsing', () {
    test('keeps only chat-completions models and maps capabilities', () async {
      final interceptor = _RecordingInterceptor(_catalog);
      final service = ServerApiService(Dio()..interceptors.add(interceptor));

      final models = await service.fetchModels(_aimlapiServer());

      // A keyed request without include=all drops capabilities.
      final request = interceptor.requests.single;
      expect(request.uri.host, 'api.aimlapi.com');
      expect(request.uri.queryParameters['include'], 'all');
      expect(request.headers['Authorization'], 'Bearer test-key');

      expect(models.map((m) => m.id), [
        'openai/gpt-4o-mini',
        'deepseek/deepseek-r1',
      ]);

      final mini = models.first;
      expect(mini.name, 'GPT-4o mini');
      expect(mini.serverType, ServerType.aimlapi);
      expect(mini.contextLength, 128000);
      expect(mini.supportsToolUse, isTrue);
      expect(mini.supportsVision, isTrue);
      expect(mini.supportsReasoning, isFalse);

      final r1 = models.last;
      expect(r1.contextLength, 64000);
      expect(r1.supportsReasoning, isTrue);
      expect(r1.supportsToolUse, isFalse);
      expect(r1.supportsVision, isFalse);
    });

    test('tolerates a malformed catalog', () {
      final server = _aimlapiServer();
      expect(ServerApiService.parseAimlapiModels(null, server), isEmpty);
      expect(
        ServerApiService.parseAimlapiModels({'data': 'x'}, server),
        isEmpty,
      );
      expect(
        ServerApiService.parseAimlapiModels({
          'data': [
            'x',
            {'type': 'openai/chat-completions'},
            {'id': 'no-info', 'type': 'openai/chat-completions'},
          ],
        }, server).single.name,
        'no-info',
      );
    });
  });
}
