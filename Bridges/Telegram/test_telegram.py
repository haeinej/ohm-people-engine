"""Mixture of private and group dialogs, with no network or account access."""
import unittest
from datetime import datetime, timezone
from types import SimpleNamespace as Obj
from unittest.mock import patch, AsyncMock
import telegram


def msg(i):
    return Obj(id=i, date=datetime.now(timezone.utc), sender_id=2, out=False,
               raw_text="private", edit_date=None, reply_to_msg_id=None)


class FakeClient:
    session = Obj(save=lambda: "new-session")
    closed = False

    async def connect(self):
        pass

    async def disconnect(self):
        self.closed = True

    async def get_me(self):
        return Obj(bot=False, id=1)

    async def iter_dialogs(self, archived, ignore_migrated):
        assert not archived
        for ident in (1, 2, -4):
            yield Obj(id=ident, input_entity=ident, entity=Obj(), message=msg(7),
                      name="Alex", is_user=ident>0)

    async def get_messages(self, peer, limit, offset_id=None):
        assert limit==100
        if offset_id:
            return [msg(4), msg(3)]
        return [msg(7), msg(6)]


class TelegramTest(unittest.IsolatedAsyncioTestCase):
    async def test_read_only(self):
        fake=FakeClient()
        request=dict(session={"owner":"1"}, refreshBefore=0, known={
            "2":{"stamp":"7/None","checked":100,"catchup":{"cursor":"5"}}})
        with patch.object(telegram, 'client', return_value=fake):
            result=await telegram.scan(request)
        self.assertTrue(fake.closed)
        self.assertEqual(result["session"]["key"],"new-session")
        direct, group = result["chats"]
        self.assertEqual(direct["peer"],"2")
        self.assertEqual(direct["backfill"][0]["id"],"4")
        self.assertTrue(group["group"])
        self.assertEqual(len(group["messages"]),2)
        self.assertIsNone(telegram.message(Obj(ttl_period=5)))

    async def test_renew_then_scan(self):
        expired = Obj(url="tg://login?token=old", wait=AsyncMock(side_effect=TimeoutError))
        user = Obj(id=110, bot=False)
        valid = Obj(url="tg://login?token=fresh", wait=AsyncMock(return_value=user))
        tg = Obj(qr_login=AsyncMock(side_effect=[expired, valid]))
        events = []
        self.assertIs(await telegram.authorize(tg, lambda **e: events.append(e)), user)
        self.assertEqual([e["url"] for e in events], [expired.url, valid.url])

    async def test_password_required_and_retry(self):
        token = Obj(url="tg://login?token=example", wait=AsyncMock(
            side_effect=telegram.errors.SessionPasswordNeededError(None)))
        user = Obj(id=110, bot=False)
        tg = Obj(qr_login=AsyncMock(return_value=token), sign_in=AsyncMock(
            side_effect=[telegram.errors.PasswordHashInvalidError(None), user]))
        events = []
        answer = AsyncMock(return_value={"password": str(id(user))})
        self.assertIs(await telegram.authorize(tg, lambda **e: events.append(e), answer), user)
        self.assertEqual([e["state"] for e in events], ["qr", "password", "password"])
        self.assertTrue(events[-1]["invalid"])
        self.assertNotIn(str(id(user)), str(events))

    async def test_updates_enabled_only_during_qr(self):
        with patch.object(telegram, "TelegramClient") as factory:
            app = {"api_id": 1234, "api_hash": "a" * 32}
            telegram.client(app, login=True)
            self.assertTrue(factory.call_args.kwargs["receive_updates"])
            telegram.client(app)
            self.assertFalse(factory.call_args.kwargs["receive_updates"])

    async def test_backward_and_send(self):
        fake = FakeClient()
        fake.send_message = AsyncMock(return_value=Obj(id=11))
        with patch.object(telegram, 'client', return_value=fake):
            result = await telegram.scan(dict(session={"owner": "1"}, known={
                "2": {"stamp": "7/None", "older": "5", "checked": 100}}, refreshBefore=0))
            self.assertEqual(result["chats"][0]["history"]["items"][0]["id"], "4")
            self.assertEqual(result["chats"][0]["history"]["next"], "")
            fake.send_message.assert_not_awaited()
            invalid = await telegram.scan(dict(session={"owner":"1"},send={"target":"3","text":"test"}))
            self.assertIn("error",invalid)
            sent = await telegram.scan(dict(session={"owner":"1"},send={"target":"2","text":"test"}))
            self.assertTrue(sent["sent"])
            fake.send_message.assert_awaited_once_with(2,"test",parse_mode=None,link_preview=False)

    async def test_long_chat_paging_cursor(self):
        fake = FakeClient()
        class Page(list):
            total = 300
        fake.get_messages = AsyncMock(side_effect=[
            Page(msg(i) for i in range(200, 100, -1)), Page([msg(100), msg(99)])])
        known = {"2":{"stamp":"7/None","checked":100,"older":"201"},
                 "-4":{"stamp":"7/None","checked":100,"startReached":True}}
        with patch.object(telegram, "client", return_value=fake), patch.object(telegram.asyncio, "sleep", new_callable=AsyncMock):
            result=await telegram.scan(dict(session={"owner":"1"}, known=known, refreshBefore=0))
        row=result["chats"][0]
        self.assertEqual(row["total"],300)
        self.assertEqual(row["history"]["from"],"201")
        self.assertEqual(row["history"]["next"],"")
        self.assertEqual(len(row["history"]["items"]),102)
        self.assertEqual(fake.get_messages.await_args.kwargs["offset_id"],101)

    async def test_account_switch(self):
        with patch.object(telegram,'client',return_value=FakeClient()):
            self.assertEqual(await telegram.scan({"session":{"owner":"5"}}),{"error":"login"})

    async def test_busy_dialog_advances_committed_gap_first(self):
        fake = FakeClient()
        fake.get_messages = AsyncMock(return_value=[msg(i) for i in range(200, 100, -1)])
        known = {"2":{"stamp":"older","checked":100,"catchup":{"cursor":"201","until":1}},
                 "-4":{"stamp":"7/None","checked":100,"startReached":True}}
        request = dict(session={"owner":"1"}, known=known, refreshBefore=0)
        result = await telegram.scan(request,connected=fake)
        row = result["chats"][0]
        self.assertEqual(row["cursor"], "101")
        self.assertEqual(len(row["backfill"]), 100)
        self.assertNotIn("stamp", row)
        fake.get_messages.assert_awaited_once_with(2,limit=100,offset_id=201)
        fake.get_messages.return_value = [msg(201)]
        with self.assertRaises(ValueError):
            await telegram.scan(request,connected=fake)
        self.assertFalse(fake.closed)


if __name__ == "__main__":
    unittest.main()
