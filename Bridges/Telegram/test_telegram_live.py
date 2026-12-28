import unittest
from types import SimpleNamespace as Row
from unittest.mock import AsyncMock
from telethon import types
from telegram_live import send_text, dispatch

class StreamTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.dialog=Row(entity=Row(),id=9,input_entity=types.InputPeerUser(9,1))
        self.op=dict(kind="send",text="fixture",randomID="42",target="9")
        self.tg=AsyncMock(return_value=Row(updates=[types.UpdateMessageID(id=73,random_id=42)]))

    async def test_retry_preserves_nonce(self):
        for i in range(2):
            self.assertEqual(await send_text(self.tg,self.dialog,self.op),dict(sent=True,id="73"))
        self.assertEqual([a.args[0].random_id for a in self.tg.await_args_list],[42,42])

    async def test_ack_must_match(self):
        for updates in ([],[types.UpdateMessageID(id=73,random_id=99)]):
            self.tg.return_value=Row(updates=updates)
            self.assertEqual(await send_text(self.tg,self.dialog,self.op),dict(error="uncertain"))

    async def test_recipient_and_ttl_denial(self):
        for original in (None,Row(id=2,chat_id=3),Row(id=2,chat_id=9,ttl_period=1),Row(id=2,chat_id=9,media=Row(ttl_seconds=1))):
            self.tg.get_messages.return_value=original
            self.assertEqual(await send_text(self.tg,self.dialog,dict(self.op,kind="reply",id="2")),dict(error="invalid"))
        for edit in (dict(target="5"),dict(randomID="0"),dict(text=" ")):
            self.assertEqual(await send_text(self.tg,self.dialog,dict(self.op,**edit)),dict(error="invalid"))
        self.assertEqual(await dispatch(self.tg,Row(id=9),{"9":self.dialog},self.op),dict(error="invalid"))
        self.tg.assert_not_awaited()

    async def test_reply(self):
        self.tg.get_messages.return_value=Row(id=2,chat_id=9)
        self.assertTrue((await send_text(self.tg,self.dialog,dict(self.op,kind="reply",id="2")))["sent"])
        self.assertEqual(self.tg.await_args.args[0].reply_to.reply_to_msg_id,2)

    async def test_session_pipe(self):
        """Use a real pipe and a mock Telegram transport. Delay the scan while edits arrive."""
        import asyncio, json, os
        from unittest.mock import patch, Mock
        import telegram_live as worker
        reader,writer=os.pipe()
        handlers=[]
        queue=asyncio.Queue()
        scanning=asyncio.Event()
        resume=asyncio.Event()
        tg=self.tg
        tg.add_event_handler=Mock(side_effect=lambda callback,event:handlers.append(callback))
        tg.get_me.return_value=Row(id=5,bot=False)
        tg.disconnected=asyncio.get_running_loop().create_future()
        async def scan(req,connected,dialogs):
            self.assertIs(tg,connected)
            scanning.set()
            await resume.wait()
            dialogs["9"]=self.dialog
            return dict(owner="5",complete=True,chats=[dict(id="9",messages=[dict(id="73")])])
        async def receive(state):
            result=await asyncio.wait_for(queue.get(),2)
            self.assertEqual(result["state"],state)
            return result
        def send(data):
            os.write(writer,(json.dumps(data)+"\n").encode())
        with os.fdopen(reader,'rb') as source,patch.object(worker.sys,"stdin",Row(buffer=source)), \
            patch.object(worker,"client",return_value=tg) as factory,patch.object(worker,"scan",scan), \
            patch.object(worker,"message",return_value=dict(id="73",text="edit")), \
            patch.object(worker,"output",side_effect=lambda **obj:queue.put_nowait(obj)):
            task=asyncio.create_task(worker.live({"session":{"owner":"5"}}))
            try:
                await receive("connected")
                send(dict(action="refresh",known={},refreshBefore=0))
                await asyncio.wait_for(scanning.wait(),2)
                await handlers[1](Row(chat_id=9,message=Row()))
                self.assertEqual((await receive("delta"))["item"]["text"],"edit")
                resume.set()
                self.assertTrue((await receive("page"))["chats"][0]["messages"][0]["preserveLive"])
                send(dict(action="perform",request="job",operation=self.op))
                response=await receive("response")
                self.assertEqual((response["request"],response["id"]),("job","73"))
                await handlers[2](Row(chat_id=9,deleted_ids=[73]))
                self.assertEqual((await receive("delta"))["deleted"],["73"])
            finally:
                os.close(writer)
                await asyncio.wait_for(task,2)
            factory.assert_called_once()
            tg.connect.assert_awaited_once()
            tg.disconnect.assert_awaited_once()

    async def test_bad_identifiers_never_send(self):
        for field in ("randomID", "id"):
            for value in (None, -1, True, "", "00", "-1", "１２", "1.0", str(2**63), "0"*5000):
                req=dict(self.op,kind="reply",id="42")
                req[field]=value
                self.assertEqual(await send_text(self.tg,self.dialog,req),{"error":"invalid"})
        self.tg.get_messages.assert_not_awaited()
        self.tg.assert_not_awaited()

    async def test_ambiguous_ack_is_not_success(self):
        for ids in ((0,), (-1,), (42,43), (2**31,)):
            self.tg.return_value=Row(updates=[types.UpdateMessageID(id=i,random_id=42) for i in ids])
            self.assertEqual(await send_text(self.tg,self.dialog,self.op),{"error":"uncertain"})

    async def test_reconnect_and_lost_ack(self):
        """Exercise fresh private pipes, one synthetic account, no automatic replay."""
        import asyncio, json, os
        from unittest.mock import patch, Mock
        from telethon import errors
        import telegram_live as worker
        held=asyncio.Event()
        seen=[]
        async def delayed(request):
            seen.append(request.random_id)
            held.set()
            await asyncio.Event().wait()
        known={"9":{"stamp":"old","catchup":{"cursor":"100","until":1}}}
        async def scan(req,connected,dialogs):
            self.assertEqual(req["known"],known)
            dialogs["9"]=self.dialog
            return dict(owner="5",complete=True,chats=[])
        for attempt in range(4):
            reader,writer=os.pipe()
            queue=asyncio.Queue()
            tg=AsyncMock()
            tg.add_event_handler=Mock()
            tg.disconnected=asyncio.get_running_loop().create_future()
            tg.get_me.return_value=Row(id=5,bot=False)
            tg.side_effect=[delayed,ValueError(),errors.FloodWaitError(None,capture=91),
                            errors.UnauthorizedError(None,"expired")][attempt]
            async def receive(expected):
                event=await asyncio.wait_for(queue.get(),2)
                self.assertEqual(event["state"],expected)
                return event
            def send(payload):
                os.write(writer,(json.dumps(payload)+"\n").encode())
            with os.fdopen(reader,"rb") as src,patch.object(worker.sys,"stdin",Row(buffer=src)), \
                    patch.object(worker,"client",return_value=tg),patch.object(worker,"scan",scan), \
                    patch.object(worker,"output",side_effect=lambda **obj:queue.put_nowait(obj)):
                task=asyncio.create_task(worker.live({"session":{"owner":"5"}}))
                try:
                    await receive("connected")
                    send(dict(action="refresh",known=known,refreshBefore=0))
                    await receive("page")
                    tg.assert_not_awaited()
                    send(dict(action="perform",request="fixture",operation=self.op))
                    if attempt == 0:
                        await asyncio.wait_for(held.wait(),2)
                    else:
                        response=await receive("response")
                        self.assertEqual(response["error"],["","uncertain","limited","login"][attempt])
                        if attempt == 2:self.assertEqual(response["seconds"],91)
                    tg.disconnected.set_result(None)
                    self.assertEqual(await asyncio.wait_for(task,2),{"error":"offline"})
                    tg.assert_awaited_once()
                    tg.disconnect.assert_awaited_once()
                    self.assertTrue(queue.empty())
                finally:
                    os.close(writer)
                    if not task.done():
                        task.cancel()
                        await asyncio.gather(task,return_exceptions=True)
        self.assertEqual(seen,[42])

    async def test_account_and_login_errors_are_distinct(self):
        from unittest.mock import patch
        import telegram_live as worker
        for me,code in [(None,"login"),(Row(bot=False,id=10),"account")]:
            tg=AsyncMock()
            tg.get_me.return_value=me
            with patch.object(worker,"client",return_value=tg):
                self.assertEqual(await worker.live({"session":{"owner":"5"}}),{"error":code})
            tg.disconnect.assert_awaited_once()
            tg.assert_not_awaited()
