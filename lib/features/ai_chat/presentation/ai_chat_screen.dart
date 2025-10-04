import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../ai_chat/data/ai_chat_repository.dart';
import 'package:google_generative_ai/google_generative_ai.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../../../features/ai_chat/data/ai_chat_store.dart';
import '../../../features/auth/presentation/auth_providers.dart';

final aiChatRepositoryProvider = Provider<AiChatRepository>((ref) {
  return AiChatRepository();
});

final aiChatStoreProvider = Provider<AiChatStore>((ref) {
  return AiChatStore(FirebaseFirestore.instance);
});

// Stream all sessions for a user
final aiChatSessionsProvider =
    StreamProvider.family<List<AiChatSessionDto>, String>((ref, userId) {
  final store = ref.watch(aiChatStoreProvider);
  return store.streamSessions(userId);
});

// Stream messages for the selected session id (requires a non-null sessionId)
final aiChatSessionMessagesProvider =
    StreamProvider.family<List<AiChatMessageDto>, ({String userId, String sessionId})>(
        (ref, args) {
  final store = ref.watch(aiChatStoreProvider);
  return store.streamMessages(args.userId, args.sessionId);
});

class AiChatScreen extends ConsumerStatefulWidget {
  static const routeName = '/ai-chat';
  const AiChatScreen({super.key});

  @override
  ConsumerState<AiChatScreen> createState() => _AiChatScreenState();
}

class _AiChatScreenState extends ConsumerState<AiChatScreen> {
  final _inputController = TextEditingController();
  final _messages = <_ChatMessage>[];
  late ChatSession _session;
  StreamSubscription<String>? _streamSub;
  bool _sending = false;

  // Session management state
  String? _lastSeedUserId;
  String? _lastSeedSessionId;
  bool _seededFromHistory = false;
  String? _currentSessionId; // Can be null for a new, unsaved session
  bool _isNewUnsavedSession = false;

  @override
  void initState() {
    super.initState();
    // Session will be created once we know the user and have history.
  }

  @override
  void dispose() {
    _inputController.dispose();
    _streamSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final authAsync = ref.watch(authStateChangesProvider);
    final user = authAsync.asData?.value;

    // Not signed in -> ask to sign in
    if (user == null) {
      return const Scaffold(
        body: Center(child: Text('Please sign in to use the AI Assistant.')),
      );
    }

    // Watch sessions list
    final sessionsAsync = ref.watch(aiChatSessionsProvider(user.uid));

    // Ensure we always have a chat session per-user even if history hasn't loaded yet
    if (_lastSeedUserId != user.uid) {
      final repo = ref.read(aiChatRepositoryProvider);
      _session = repo.createSessionWithHistory(const []);
      _lastSeedUserId = user.uid;
      _seededFromHistory = false;
      _messages.clear();
      _currentSessionId = null;
      _lastSeedSessionId = null;
      _isNewUnsavedSession = true; // Start with a new, unsaved session
    }

    // Handle sessions stream: select first session if none selected; create if empty
    sessionsAsync.whenData((sessions) {
      if (_isNewUnsavedSession) {
        // Do nothing, we are already in a new unsaved session state.
      } else if (_currentSessionId != null && sessions.any((s) => s.id == _currentSessionId)) {
        // keep current selection
      } else if (sessions.isNotEmpty) {
        // if nothing selected, fall back to the most recent existing session
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          setState(() {
            _selectSessionInternal(user.uid, sessions.first.id);
          });
        });
      } else {
        // no sessions exist (e.g., after deleting all) -> go to new session state
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _newSession(user.uid);
        });
      }
    });

    return Scaffold(
      appBar: AppBar(
        title: const Text('AI Assistant'),
        actions: [
          IconButton(
            tooltip: 'New chat',
            icon: const Icon(Icons.add_comment_outlined),
            onPressed: () => _newSession(user.uid),
          ),
        ],
      ),
      body: Row(
        children: [
          // Sidebar sessions list
          SizedBox(
            width: 280,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.all(12.0),
                  child: Text('Your Chats', style: Theme.of(context).textTheme.titleMedium),
                ),
                Expanded(
                  child: sessionsAsync.when(
                    data: (sessions) {
                      return ListView.builder(
                        itemCount: sessions.length,
                        itemBuilder: (context, index) {
                          final s = sessions[index];
                          final selected = s.id == _currentSessionId;
                          return ListTile(
                            selected: selected,
                            title: Text(
                              s.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              _relativeTime(s.updatedAt.toDate()),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                            onTap: () => _switchSession(user.uid, s.id),
                            trailing: PopupMenuButton<String>(
                              onSelected: (value) {
                                switch (value) {
                                  case 'rename':
                                    _renameSessionDialog(user.uid, s.id, s.title);
                                    break;
                                  case 'clear':
                                    _clearSession(user.uid, s.id);
                                    break;
                                  case 'delete':
                                    _deleteSession(user.uid, s.id);
                                    break;
                                }
                              },
                              itemBuilder: (context) => [
                                const PopupMenuItem(value: 'rename', child: Text('Rename')),
                                const PopupMenuItem(value: 'clear', child: Text('Clear messages')),
                                const PopupMenuItem(
                                    value: 'delete', child: Text('Delete chat')),
                              ],
                            ),
                          );
                        },
                      );
                    },
                    loading: () => const Center(child: CircularProgressIndicator()),
                    error: (e, _) => Center(child: Text('Failed to load sessions: $e')),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(12.0),
                  child: OutlinedButton.icon(
                    onPressed: () => _newSession(user.uid),
                    icon: const Icon(Icons.add),
                    label: const Text('New chat'),
                  ),
                ),
              ],
            ),
          ),
          const VerticalDivider(width: 1),
          // Chat area
          Expanded(
            child: _buildChatArea(context, user.uid),
          ),
        ],
      ),
    );
  }

  Widget _buildChatArea(BuildContext context, String userId) {
    final sessionId = _currentSessionId;
    // If we are in a new, unsaved session (no sessionId yet), render the chat UI
    // instead of showing a loading spinner. This avoids getting stuck on a spinner
    // right after login or when creating a brand new chat.
    if (sessionId == null && _isNewUnsavedSession) {
      return Column(
        children: [
          Expanded(child: _buildMessagesList(context)),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(8.0),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _inputController,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(userId),
                      decoration: const InputDecoration(
                        hintText: 'Ask me anything... (Gemini)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton(
                    onPressed: _sending ? null : () => _send(userId),
                    icon: const Icon(Icons.send),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    } else if (sessionId == null) {
      // Not a new unsaved session but no session id selected yet -> temporary loading
      return const Center(child: CircularProgressIndicator());
    }

    final messagesAsync = ref.watch(
        aiChatSessionMessagesProvider((userId: userId, sessionId: sessionId)));

    // When messages for the selected session arrive, seed the local UI and model once
    messagesAsync.whenData((items) {
      if (!_seededFromHistory || _lastSeedSessionId != sessionId) {
        final repo = ref.read(aiChatRepositoryProvider);
        final historyContent = <Content>[];
        final local = <_ChatMessage>[];
        for (final m in items) {
          if (m.role == 'user') {
            historyContent.add(Content.text(m.text));
            local.add(_ChatMessage(role: MessageRole.user, text: m.text));
          } else {
            historyContent.add(Content.text(m.text));
            local.add(_ChatMessage(role: MessageRole.model, text: m.text));
          }
        }
        _session = repo.createSessionWithHistory(historyContent);
        setState(() {
          _messages
            ..clear()
            ..addAll(local);
          _seededFromHistory = true;
          _lastSeedSessionId = sessionId;
        });
      }
    });

    return Column(
      children: [
        Expanded(
          child: _isNewUnsavedSession
              ? _buildMessagesList(context)
              : messagesAsync.when(
                  data: (_) => _buildMessagesList(context),
                  loading: () => const Center(child: CircularProgressIndicator()),
                  error: (e, _) => Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Padding(
                        padding: const EdgeInsets.all(8.0),
                        child: Text(
                          'Failed to load history (you can still chat):\n$e',
                          textAlign: TextAlign.center,
                        ),
                      ),
                      Expanded(child: _buildMessagesList(context)),
                    ],
                  ),
                ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(8.0),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _inputController,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _send(userId),
                    decoration: const InputDecoration(
                      hintText: 'Ask me anything... (Gemini)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  onPressed: _sending ? null : () => _send(userId),
                  icon: const Icon(Icons.send),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildMessagesList(BuildContext context) {
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      itemCount: _messages.length,
      itemBuilder: (context, index) {
        final m = _messages[index];
        final isUser = m.role == MessageRole.user;
        return Align(
          alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 6),
            padding: const EdgeInsets.all(12),
            constraints: const BoxConstraints(maxWidth: 720),
            decoration: BoxDecoration(
              color: isUser
                  ? Theme.of(context).colorScheme.primaryContainer
                  : Theme.of(context).colorScheme.surfaceVariant,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(m.text),
          ),
        );
      },
    );
  }

  Future<void> _send(String userId) async {
    final text = _inputController.text.trim();
    if (text.isEmpty || _sending) return;

    final store = ref.read(aiChatStoreProvider);
    String sessionId;

    if (_isNewUnsavedSession) {
      // This is the first message in a new chat. Create the session now.
      final newId = await store.createSession(userId, title: _deriveTitle(text));
      if (!mounted) return;
      setState(() {
        _currentSessionId = newId;
        _isNewUnsavedSession = false;
      });
      sessionId = newId;
    } else {
      sessionId = _currentSessionId!;
    }

    setState(() {
      _messages.add(_ChatMessage(role: MessageRole.user, text: text));
      _inputController.clear();
      _sending = true;
    });

    final repo = ref.read(aiChatRepositoryProvider);
    // Save user message to Firestore
    unawaited(store.addUserMessage(userId, sessionId, text));
    final aiMsg = _ChatMessage(role: MessageRole.model, text: '');
    setState(() => _messages.add(aiMsg));

    try {
      _streamSub = repo.sendMessageStream(_session, text).listen((chunk) {
        setState(() {
          final current = _messages.last;
          _messages[_messages.length - 1] =
              current.copyWith(text: current.text + chunk);
        });
      }, onError: (e) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('AI error: $e')),
        );
      }, onDone: () {
        setState(() => _sending = false);
        // Persist the final AI message
        final reply = _messages.isNotEmpty ? _messages.last.text : '';
        if (reply.isNotEmpty) {
          unawaited(store.addModelMessage(userId, sessionId, reply));
        }
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('AI error: $e')),
        );
      }
      setState(() => _sending = false);
    }
  }

  void _switchSession(String userId, String sessionId) {
    if (_currentSessionId == sessionId) return;
    setState(() {
      _selectSessionInternal(userId, sessionId);
    });
  }

  void _selectSessionInternal(String userId, String sessionId) {
    _currentSessionId = sessionId;
    _seededFromHistory = false;
    _lastSeedSessionId = null;
    _messages.clear();
    // Create a fresh model chat for this session; the actual history is added when stream arrives
    final repo = ref.read(aiChatRepositoryProvider);
    _session = repo.createSessionWithHistory(const []);
  }

  Future<void> _newSession(String userId) async {
    await _streamSub?.cancel();
    setState(() {
      _messages.clear();
      _currentSessionId = null;
      _lastSeedSessionId = null;
      _seededFromHistory = false;
      _sending = false;
      _isNewUnsavedSession = true;
      final repo = ref.read(aiChatRepositoryProvider);
      _session = repo.createSessionWithHistory(const []);
    });
  }


  Future<void> _renameSessionDialog(String userId, String sessionId, String currentTitle) async {
    final controller = TextEditingController(text: currentTitle);
    final result = await showDialog<String>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Rename chat'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(hintText: 'Title'),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.pop(context, controller.text),
                child: const Text('Save')),
          ],
        );
      },
    );

    if (result != null) {
      final store = ref.read(aiChatStoreProvider);
      await store.renameSession(userId, sessionId, result);
    }
  }

  Future<void> _deleteSession(String userId, String sessionId) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete chat?'),
        content: const Text('This will remove the chat and its messages permanently.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
        ],
      ),
    );
    if (ok == true) {
      final store = ref.read(aiChatStoreProvider);
      await store.deleteSession(userId, sessionId);
      if (!mounted) return;
      // Let the sessions stream pick next session; clear current selection if deleted
      if (_currentSessionId == sessionId) {
        setState(() {
          _currentSessionId = null;
          _messages.clear();
          _seededFromHistory = false;
          _lastSeedSessionId = null;
        });
      }
    }
  }

  Future<void> _clearSession(String userId, String sessionId) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear messages?'),
        content: const Text('This will remove all messages in this chat.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true), child: const Text('Clear')),
        ],
      ),
    );
    if (ok == true) {
      final store = ref.read(aiChatStoreProvider);
      await store.clearSession(userId, sessionId);
      if (!mounted) return;
      setState(() {
        _messages.clear();
        _seededFromHistory = false;
        _lastSeedSessionId = null;
      });
    }
  }

  String _deriveTitle(String firstMessage) {
    // Simple title derivation logic
    if (firstMessage.length > 30) {
      return '${firstMessage.substring(0, 30)}...';
    }
    return firstMessage;
  }

  String _relativeTime(DateTime time) {
    final now = DateTime.now();
    final diff = now.difference(time);
    if (diff.inSeconds < 60) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    return '${diff.inDays}d ago';
  }
}

enum MessageRole { user, model }

class _ChatMessage {
  final MessageRole role;
  final String text;
  const _ChatMessage({required this.role, required this.text});

  _ChatMessage copyWith({MessageRole? role, String? text}) =>
      _ChatMessage(role: role ?? this.role, text: text ?? this.text);
}
