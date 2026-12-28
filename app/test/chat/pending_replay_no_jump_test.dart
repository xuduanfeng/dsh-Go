// Reading-position regression for the scroll-jump root cause: an increase of
// the pending count used to be treated as "this device just sent something"
// and forced the list to the bottom, even while the person was scrolling up
// through history. Two producers could raise the count without a local send:
// a reconnect replaying a prompt the server had already echoed back, and
// plugin-injected inbox context (issue #3169). The fix remembers echoed
// requestIds, filters plugin:* sources, and only force-follows on a real
// local send (ChatState.localSendSerial).

import 'package:dsh_app/ui/chat/widgets/user_bubble.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/pending_notice_harness.dart';

void main() {
  testWidgets('an echoed prompt replayed into the inbox is not counted again', (tester) async {
    final h = PendingNoticeHarness();
    addTearDown(h.dispose);
    await h.mount(tester);
    h.snapshot(const []);
    await h.settle(tester);
    expect(await h.chat.send('帮我看看这个项目'), isTrue);
    await h.settle(tester);
    final requestId = h.client.sent.single.requestId;
    expect(h.state.pending.length, 1);
    // The server echoes the person's message: the local optimistic copy leaves.
    h.log('user/message', pendingMessage(id: 'mine', text: '帮我看看这个项目', source: {'kind': 'user', 'rpcId': requestId}));
    await h.settle(tester);
    expect(h.state.pending, isEmpty);
    // A new watch replays the same prompt still sitting in the server inbox.
    h.snapshot([
      pendingMessage(id: 'mine', text: '帮我看看这个项目', source: {'kind': 'user', 'rpcId': requestId}),
    ], slot: 'next-turn', resync: true);
    await h.settle(tester);
    expect(h.state.pending, isEmpty, reason: 'the echoed prompt must not be re-counted as a new send');
  });

  testWidgets('a plugin-injected inbox item never shows as a waiting prompt', (tester) async {
    final h = PendingNoticeHarness();
    addTearDown(h.dispose);
    await h.mount(tester);
    h.snapshot([
      pendingMessage(id: 'plug-1', text: 'session-start context from a plugin', source: {'kind': 'plugin:demo'}),
    ], slot: 'next-turn');
    await h.settle(tester);
    expect(h.state.pending, isEmpty);
    expect(find.byType(UserBubble), findsNothing);
    expect(find.text('未发送'), findsNothing);
    // A live insertion behaves the same way.
    h.splice([
      pendingMessage(id: 'plug-2', text: 'another plugin note', source: {'kind': 'plugin:demo'}),
    ], slot: 'next-turn');
    await h.settle(tester);
    expect(h.state.pending, isEmpty);
    expect(find.text('撤回'), findsNothing);
  });

  testWidgets('localSendSerial counts successful local sends', (tester) async {
    final h = PendingNoticeHarness();
    addTearDown(h.dispose);
    await h.mount(tester);
    h.snapshot(const []);
    await h.settle(tester);
    expect(h.state.localSendSerial, 0);
    expect(await h.chat.send('第一条'), isTrue);
    await h.settle(tester);
    expect(h.state.localSendSerial, 1);
    expect(await h.chat.send('第二条'), isTrue);
    await h.settle(tester);
    expect(h.state.localSendSerial, 2);
    // An echoed replay does not touch the serial: only send() does.
    final requestId = h.client.sent.first.requestId;
    h.log('user/message', pendingMessage(id: 'mine-1', text: '第一条', source: {'kind': 'user', 'rpcId': requestId}));
    await h.settle(tester);
    expect(h.state.localSendSerial, 2);
  });
}