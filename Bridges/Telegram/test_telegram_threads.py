import unittest
from datetime import datetime, timezone
from types import SimpleNamespace as Obj
from unittest.mock import AsyncMock, Mock
from telethon import types, utils
from telegram import message
from telegram_actions import execute
from telegram_threads import read_only, thread_action


def msg(ident, chat_id, reply=None, **kw):
    return Obj(id=ident, chat_id=chat_id, date=datetime.now(timezone.utc),
               reply_to_msg_id=reply, sender_id=17, raw_text="test", media=None,
               ttl_period=None, out=False, **kw)


class TestThreads(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.tg = AsyncMock()
        self.dialog = Obj(id=-1000000000001, input_entity=types.InputPeerChannel(1, 4),
                          entity=Obj(broadcast=True))
        self.post = msg(83, self.dialog.id, post=True, views=140,
                        replies=types.MessageReplies(2, 1, comments=True, channel_id=2))
        self.tg.get_messages.return_value = self.post
        self.group = types.Channel(id=2, title="Discussion", photo=types.ChatPhotoEmpty(),
                                   date=None, megagroup=True, access_hash=77)
        self.tg.return_value = Obj(chats=[self.group],
                                   messages=[Obj(id=21, peer_id=types.PeerChannel(2))])
        self.tg.send_message.return_value = Obj(id=123)
        self.action = dict(kind='respond', id='83', text='comment')

    async def test_scoped_photo_history(self):
        page = []
        for i in range(1, 23):
            item = msg(i, self.dialog.id if i != 21 else 900)
            item.sender_id = i
            item.sender = Obj(photo=Obj(), id=i)
            page.append(item)
        page[-1].ttl_period = 30
        self.tg.get_messages.return_value = page
        self.tg.download_profile_photo.return_value = b"\xff\xd8test"
        op = dict(kind="assets", ids=list(range(1, 23)))
        result = await execute(self.tg, self.dialog, op, True)
        self.assertEqual(set(result["faces"]), set(map(str, range(1, 21))))
        self.assertEqual(len(result["items"]), 20)
        self.assertEqual(self.tg.download_profile_photo.await_count, 20)
        with self.assertRaises(ValueError):
            await execute(self.tg, self.dialog, dict(kind="assets", ids=["3"]*41), True)
        self.tg.send_read_acknowledge.assert_not_awaited()

    async def test_member_media_page_scope(self):
        self.dialog.dialog = Obj(read_outbox_max_id=1)
        self.dialog.unread_count = 0
        anchor = msg(60, self.dialog.id, sender=types.User(id=17, first_name="June"))
        others = [msg(i, self.dialog.id) for i in range(50, 20, -1)]
        for m in others:
            m.sender_id = 18
        self.tg.get_messages.side_effect = [anchor, others, [msg(19, 123), msg(18, self.dialog.id)]]
        op = dict(kind="recent", shared="Media", id="60")
        result = await execute(self.tg, self.dialog, op, True)
        self.assertEqual([m["id"] for m in result["items"]], ["18"])
        self.assertEqual(result["member"]["label"], "June")
        self.assertEqual(self.tg.get_messages.await_args.kwargs["offset_id"], 21)
        self.assertNotIn("from_user", self.tg.get_messages.await_args.kwargs)
        self.tg.get_messages.side_effect = [msg(60, 123)]
        with self.assertRaises(ValueError):
            await execute(self.tg, self.dialog, op, True)

    def test_video_preview_honors_spoiler_and_ttl(self):
        from telegram_actions import thumbnail
        size = types.PhotoSize("m", 320, 240, 1000)
        media = types.MessageMediaDocument(document=Obj(mime_type="video/mp4", thumbs=[size]))
        item = Obj(media=media)
        self.assertIs(thumbnail(item), size)
        media.spoiler = True
        self.assertIsNone(thumbnail(item))
        media.spoiler = False
        media.ttl_seconds = 15
        self.assertIsNone(thumbnail(item))

    async def test_channel_reaction_and_remove(self):
        for chosen in (False, True):
            self.post.reactions = Obj(results=[types.ReactionCount(
                reaction=types.ReactionEmoji("❤"), count=1, chosen_order=0 if chosen else None)])
            await execute(self.tg, self.dialog, dict(kind='react', id='83', emoji='❤️', remove=chosen), True)
            req = self.tg.await_args.args[0]
            self.assertEqual(req.msg_id, 83)
            self.assertEqual(req.reaction, [] if chosen else [types.ReactionEmoji('❤')])
            self.assertTrue(bytes(req))
        self.tg.send_message.assert_not_awaited()
        with self.assertRaises(ValueError):
            await execute(self.tg, self.dialog, dict(kind='reply', id='83', text='reply'), True)

    async def test_comment_is_bound_to_linked_group(self):
        self.assertEqual(message(self.post)['comments'], 2)
        await thread_action(self.tg, self.dialog, self.action, None)
        self.tg.send_message.assert_awaited_once_with(utils.get_input_peer(self.group), 'comment',
                                                   reply_to=21, parse_mode=None, link_preview=False)

    async def test_attachment_is_bound_to_linked_group(self):
        self.tg.send_file.return_value = Obj(id=67)
        action = dict(self.action, text="", name="document.txt", bytes="aGVsbG8=")
        await thread_action(self.tg, self.dialog, action, None)
        args = self.tg.send_file.await_args
        self.assertEqual(args.args[0], utils.get_input_peer(self.group))
        self.assertEqual(args.kwargs['reply_to'], 21)
        self.assertEqual(args.args[1].read(), b'hello')
        self.tg.send_message.assert_not_awaited()

    async def test_no_discussion_or_unrelated_group(self):
        self.post.replies.channel_id = 3
        with self.assertRaises(ValueError):
            await thread_action(self.tg, self.dialog, self.action, None)
        self.post.replies.comments = False
        with self.assertRaises(ValueError):
            await thread_action(self.tg, self.dialog, self.action, None)
        self.tg.send_message.assert_not_awaited()

    async def test_reply_to_another_post_is_rejected(self):
        self.tg.get_messages.side_effect = [self.post, msg(25, utils.get_peer_id(self.group), 22)]
        with self.assertRaises(ValueError):
            await thread_action(self.tg, self.dialog, dict(self.action, reply='25'), None)
        self.tg.send_message.assert_not_awaited()

    async def test_forum_reply_header(self):
        self.dialog.entity = Obj(forum=True)
        topic = Mock(spec=types.ForumTopic, id=83, closed=False, hidden=False)
        self.tg.return_value = Obj(topics=[topic])
        self.tg.get_messages.return_value = msg(108, self.dialog.id, 83,
            reply_to=types.MessageReplyHeader(forum_topic=True, reply_to_msg_id=83))
        self.assertFalse(message(self.tg.get_messages.return_value)["reply"])
        await thread_action(self.tg, self.dialog, dict(self.action,reply='108'), None)
        self.assertEqual(self.tg.send_message.await_args.kwargs['reply_to'], 108)
        topic.closed = True
        with self.assertRaises(ValueError):
            await thread_action(self.tg, self.dialog, self.action, None)
        self.assertEqual(self.tg.send_message.await_count, 1)

    async def test_group_permissions(self):
        self.assertTrue(read_only(self.dialog.entity))
        self.assertFalse(read_only(Obj(broadcast=True, admin_rights=Obj(post_messages=True))))
        self.assertTrue(read_only(Obj(default_banned_rights=Obj(send_plain=True))))
        self.assertFalse(read_only(Obj(megagroup=True)))
