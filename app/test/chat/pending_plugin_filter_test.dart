// Regression tests for the pending-filter fix (issue #4586): plugin-injected
// inbox context must never be counted as a waiting prompt, and a local send
// must not be re-counted when the server replays the same requestId back.

import 'package:flutter_test/flutter_test.dart';

import 'support/pending_notice_harness.dart';

void main() {
  testWidgets('a plugin-injected inbox item never enters pending', (tester) async {
    final h = PendingNoticeHarness();
    addTearDown(h.dispose);
    await h.mount(tester);
    // A plugin:relay injection is excluded by its sourceKind (plugin:*); with
    // no requestId it would otherwise fall back to the inbox id and be counted.
    h.snapshot([
      pendingMessage(id: 'plug-relay-1', text: 'relayed context from a plugin', source: {'kind': 'plugin:relay'}),
    ], slot: 'next-step');
    await h.settle(tester);
    expect(h.state.pending, isEmpty, reason: 'plugin-injected inbox items must never enter pending');
  });

  testWidgets('a locally sent prompt is not re-counted when the same requestId is replayed', (tester) async {
    final h = PendingNoticeHarness();
    addTearDown(h.dispose);
    await h.mount(tester);
    h.snapshot(const []);
    await h.settle(tester);
    expect(await h.chat.send('帮我看看这个项目'), isTrue);
    await h.settle(tester);
    expect(h.state.pending.length, 1);
    final requestId = h.client.sent.last.requestId;
    // The server echo arrives as a user/message log event (not an inbox
    // splice): _dropEchoed removes the optimistic copy and remembers the id.
    h.log('user/message', pendingMessage(id: 'mine', text: '帮我看看这个项目', source: {'kind': 'user', 'rpcId': requestId}));
    await h.settle(tester);
    expect(h.state.pending, isEmpty, reason: 'the echoed prompt must clear the local optimistic copy');
    // A later replay of the same requestId in the inbox must not re-count it.
    h.snapshot([
      pendingMessage(id: 'mine', text: '帮我看看这个项目', source: {'kind': 'user', 'rpcId': requestId}),
    ], slot: 'next-turn', resync: true);
    await h.settle(tester);
    expect(h.state.pending, isEmpty, reason: 'the echoed prompt must not be re-counted as a new send');
  });
}