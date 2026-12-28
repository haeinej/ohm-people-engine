import unittest
from types import SimpleNamespace as Obj
from unittest.mock import AsyncMock
from datetime import datetime, timezone
from telethon import types
from telegram_actions import execute, describe, thumbnail


class TestActions(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.msg = Obj(id=8, chat_id=2, out=False, ttl_period=None, media=None)
        self.client = AsyncMock()
        self.client.get_messages.return_value = self.msg
        self.dialog = Obj(id=2, input_entity=2)
        self.act = dict(kind='reply', id='8', text='hello')

    async def run_action(self, **kw):
        return await execute(self.client, self.dialog, dict(self.act, **kw), False)

    async def test_cross_chat(self):
        self.msg.chat_id = 3
        self.msg.out = True
        for kind in ('reply', 'delete', 'edit', 'forward', 'pin', 'read', 'download'):
            with self.assertRaises(ValueError):
                await self.run_action(kind=kind)
        self.client.delete_messages.assert_not_awaited()
        self.client.send_read_acknowledge.assert_not_awaited()

    async def test_protected(self):
        for kind in ('edit', 'delete'):
            with self.assertRaises(ValueError):
                await self.run_action(kind=kind)
        self.msg.ttl_period = 1
        self.assertEqual(describe(self.msg), {})
        with self.assertRaises(ValueError):
            await self.run_action()
        with self.assertRaises(ValueError):
            await execute(self.client, self.dialog, self.act, True)

    async def test_reply(self):
        self.client.send_message.return_value = Obj(id=9)
        self.assertEqual((await self.run_action())['id'], '9')
        self.client.send_message.assert_awaited_once_with(
            2, 'hello', reply_to=8, parse_mode=None, link_preview=False)
        self.client.send_read_acknowledge.assert_not_awaited()

    async def test_explicit_read(self):
        await self.run_action(kind='read')
        self.client.send_read_acknowledge.assert_awaited_once_with(2, max_id=8)

    async def test_attachment(self):
        self.client.send_file.return_value = Obj(id=9)
        await self.run_action(kind='upload', name='demo.txt', bytes='aGVsbG8=', id=None)
        self.assertEqual(self.client.send_file.await_args.args[1].read(), b'hello')

    def test_phone_event(self):
        self.msg.action = types.MessageActionPhoneCall(call_id=1, duration=13)
        self.assertEqual(describe(self.msg)["call"],
                         dict(duration=13, missed=False, declined=False, video=False))
        self.msg.action = types.MessageActionPhoneCall(call_id=2, video=True,
                                                       reason=types.PhoneCallDiscardReasonMissed())
        self.assertTrue(describe(self.msg)["call"]["missed"])
        self.msg.ttl_period = 10
        self.assertEqual(describe(self.msg), {})

    async def test_recent_album_and_pins(self):
        small = types.PhotoSize("m", 320, 240, 1000)
        photo = Obj(id=19, sizes=[small, types.PhotoSize("x", 800, 600, 70000)])
        self.msg.media = types.MessageMediaPhoto(photo=photo)
        self.msg.file = Obj(name=None, size=1234, ext=".jpg", mime_type="image/jpeg")
        self.msg.grouped_id = 5
        self.msg.date = datetime.now(timezone.utc)
        self.msg.sender_id = 5
        self.msg.reply_to_msg_id = None
        self.msg.raw_text = ""
        self.dialog.entity = Obj()
        self.dialog.dialog = Obj(read_outbox_max_id=7)
        self.dialog.unread_count = 1
        self.client.get_messages.side_effect = [[self.msg], [self.msg, Obj(ttl_period=10)]]
        self.client.download_media.return_value = b"\xff\xd8sample"
        result = await execute(self.client, self.dialog, dict(kind="recent", previews=True), True)
        row = result["items"][0]
        self.assertEqual(len(result["pins"]), 1)
        self.assertEqual(row["file"]["album"], "5")
        self.assertEqual(row["ratio"], 4 / 3)
        self.assertTrue(row["preview"])
        self.client.download_media.assert_awaited_once_with(self.msg, file=bytes, thumb=small)
        self.client.send_read_acknowledge.assert_not_awaited()
        self.msg.media.spoiler = True
        self.assertIsNone(thumbnail(self.msg))
        self.msg.media.spoiler = False
        self.msg.media.ttl_seconds = 20
        self.assertIsNone(thumbnail(self.msg))

    async def test_notifications_scoped_to_dialog(self):
        self.dialog.input_entity = types.InputPeerUser(1, 2)
        self.client.return_value = True
        for kind in ("mute", "unmute"):
            await self.run_action(kind=kind, id=None)
            request = self.client.await_args.args[0]
            self.assertIs(request.peer.peer, self.dialog.input_entity)
            self.assertEqual(bool(request.settings.mute_until), kind == "mute")
            self.assertTrue(bytes(request))

    async def test_saved(self):
        await self.run_action(kind='forward', to='self')
        self.client.forward_messages.assert_awaited_once_with('me', self.msg)


if __name__ == '__main__':
    unittest.main()

class DialogActions(unittest.IsolatedAsyncioTestCase):
    async def test_pin_archive(self):
        client=AsyncMock()
        client.return_value=True
        dialog=Obj(input_entity=types.InputPeerUser(1,2))
        for kind,flag in [('pinChat',True),('unpinChat',False)]:
            result=await execute(client,dialog,dict(kind=kind),True)
            self.assertTrue(result['ok'])
            self.assertEqual(client.await_args.args[0].pinned,flag)
        for kind,folder in [('archiveChat',1),('restoreChat',0)]:
            await execute(client,dialog,dict(kind=kind),False)
            client.edit_folder.assert_awaited_with(dialog.input_entity,folder)
        client.return_value=False
        with self.assertRaises(ValueError):
            await execute(client,dialog,dict(kind='pinChat'),False)
        client.send_message.assert_not_awaited()
