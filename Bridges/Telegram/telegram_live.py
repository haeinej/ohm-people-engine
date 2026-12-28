"""Single authenticated Telethon connection. No listening socket or credentials in logs."""
import asyncio
import json
import sys
from telethon import errors, events, functions, types, utils
from telegram import client, message, scan, output
from telegram_actions import execute
from telegram_threads import read_only

ACTIONS={"assets","react","edit","delete","forward","download","upload","recent","read",
         "pin","unpin","pinChat","unpinChat","archiveChat","restoreChat","mute","unmute"}

def positive_id(value, bits=32):
    if isinstance(value, str) and value.isascii() and value.isdecimal() and len(value) <= 19:
        parsed = int(value)
        if str(parsed) == value and 0 < parsed < (1 << (bits - 1)):
            return parsed
    return None


def acknowledgement(response, nonce):
    # Only Telegram's short response or an exact random_id mapping proves
    # acceptance. Never match outgoing messages by text, sender or timestamp.
    if isinstance(response,types.UpdateShortSentMessage):
        identifiers = [response.id]
    else:
        identifiers = [event.id for event in getattr(response, "updates", ())
                       if isinstance(event, types.UpdateMessageID) and event.random_id == nonce]
    if len(identifiers) == 1 and positive_id(str(identifiers[0])) is not None:
        return {"sent": True, "id": str(identifiers[0])}
    return {"error": "uncertain"}


async def send_text(tg, dialog, op):
    text=op.get("text")
    nonce=positive_id(op.get("randomID"), bits=64)
    if (not isinstance(text,str) or not text.strip() or len(text)>4096 or nonce is None
            or op.get("kind") not in ("send", "reply")
            or read_only(dialog.entity) or str(dialog.id)!=op.get("target")):
        return {"error":"invalid"}
    parent=None
    if op["kind"]=="reply":
        mid=positive_id(op.get("id"))
        if mid is None:
            return {"error":"invalid"}
        original=await tg.get_messages(dialog.input_entity,ids=mid)
        if (not original or original.id!=mid or original.chat_id!=dialog.id or
                getattr(original,"ttl_period",None) or getattr(getattr(original,"media",None),"ttl_seconds",None)):
            return {"error":"invalid"}
        parent=types.InputReplyToMessage(reply_to_msg_id=mid)
    req=functions.messages.SendMessageRequest(peer=dialog.input_entity,message=text,random_id=nonce,
                                              no_webpage=True,reply_to=parent)
    return acknowledgement(await tg(req), nonce)

async def dispatch(tg, me, dialogs, op):
    target=op.get("target")
    d=dialogs.get(target)
    if not d:
        async for row in tg.iter_dialogs(archived=None,ignore_migrated=True):
            if str(row.id)==target:
                d=row
                break
    if not d or d.id==me.id or getattr(d.entity,"left",False) or getattr(d.entity,"deleted",False):
        return {"error":"invalid"}
    if op["kind"] in ("send","reply"):
        return await send_text(tg,d,op)
    if op["kind"] not in ACTIONS:
        return {"error":"invalid"}
    return await execute(tg,d,op,read_only(d.entity),me)

async def live(req):
    credentials=req["session"]
    owner=credentials["owner"]
    tg=client(credentials,login=True)
    dialogs={}
    tasks=set()
    transport=None
    try:
        await asyncio.wait_for(tg.connect(),20)
        me=await asyncio.wait_for(tg.get_me(),20)
        if not me:
            return {"error":"login"}
        if me.bot or str(me.id)!=owner:
            return {"error":"account"}
        changed={}
        unscoped=set()
        scanning=False
        async def received(e):
            if e.chat_id is None or e.chat_id==me.id: return
            item=message(e.message)
            if not item:return
            target=str(e.chat_id)
            if scanning:changed[target,item["id"]]=item
            sender=getattr(e.message,"sender",None)
            output(state="delta",owner=owner,target=target,item=item,
                   name=utils.get_display_name(sender) if sender else "")
        async def removed(e):
            if e.chat_id is not None:
                output(state="delta",owner=owner,target=str(e.chat_id),deleted=[str(i) for i in e.deleted_ids])
            else:
                # Unscoped deletions can only match non-channel messages.
                if scanning:unscoped.update(str(i) for i in e.deleted_ids)
                output(state="unscoped",owner=owner,deleted=[str(i) for i in e.deleted_ids])
        tg.add_event_handler(received,events.NewMessage())
        tg.add_event_handler(received,events.MessageEdited())
        tg.add_event_handler(removed,events.MessageDeleted())
        output(state="connected",owner=owner)
        reader=asyncio.StreamReader(limit=24*1024*1024)
        transport,_=await asyncio.get_running_loop().connect_read_pipe(lambda:asyncio.StreamReaderProtocol(reader),sys.stdin.buffer)

        async def action(cmd):
            try:
                result=await asyncio.wait_for(dispatch(tg,me,dialogs,cmd["operation"]),65)
            except errors.FloodWaitError as e:
                result={"error":"limited","seconds":max(1,e.seconds)}
            except (errors.UnauthorizedError,errors.AuthKeyError):
                result={"error":"login"}
            except (errors.ChatWriteForbiddenError,errors.MessageTooLongError,errors.MessageIdInvalidError):
                result={"error":"invalid"}
            except Exception:
                result={"error":"uncertain"}
            output(state="response",request=cmd["request"],**result)
        async def refresh(cmd):
            nonlocal scanning
            scanning=True
            changed.clear()
            unscoped.clear()
            try:
                request={"session":credentials,"known":cmd["known"],"refreshBefore":cmd["refreshBefore"]}
                latest={}
                page=await asyncio.wait_for(scan(request,connected=tg,dialogs=latest),90)
                if page.get("complete"):
                    dialogs.clear()
                    dialogs.update(latest)
                for chat in page.get("chats",[]):
                    for rows in (chat.get("messages",[]),chat.get("backfill",[]),chat.get("history",{}).get("items",[])):
                        for item in rows:
                            newer=changed.get((chat["id"],item["id"]))
                            if newer:
                                # A first-time dialog may not yet exist in the
                                # ledger, so ship the edited contents as well.
                                item.clear()
                                item.update(newer,preserveLive=True)
                output(state="page",**page)
                if unscoped:
                    output(state="unscoped",owner=owner,deleted=sorted(unscoped))
            except errors.FloodWaitError as e:
                output(state="cooldown",seconds=max(1,e.seconds))
            except (errors.UnauthorizedError,errors.AuthKeyError):
                output(error="login")
            except Exception:
                output(error="offline")
            finally:
                scanning=False
                changed.clear()
                unscoped.clear()
        async def read():
            refresh_task=None
            while raw:=await reader.readline():
                cmd=json.loads(raw)
                if cmd.get("action")=="refresh":
                    if refresh_task is None or refresh_task.done():
                        refresh_task=asyncio.create_task(refresh(cmd))
                        tasks.add(refresh_task)
                        refresh_task.add_done_callback(tasks.discard)
                elif cmd.get("action")=="perform" and cmd.get("request"):
                    if len(tasks)>10:
                        output(state="response",request=cmd["request"],error="limited",seconds=5)
                        continue
                    task=asyncio.create_task(action(cmd))
                    tasks.add(task)
                    task.add_done_callback(tasks.discard)
        async def heartbeat():
            while True:
                await asyncio.sleep(25)
                await asyncio.wait_for(tg(functions.updates.GetStateRequest()),18)
                output(state="alive")
        listeners=[asyncio.create_task(read()),asyncio.create_task(heartbeat())]
        tasks.update(listeners)
        done,_=await asyncio.wait([*listeners,tg.disconnected],return_when=asyncio.FIRST_COMPLETED)
        for finished in done:
            if not finished.cancelled():
                finished.result()  # Preserve auth expiry and FloodWait on heartbeat.
        return {"error":"offline"}
    finally:
        if transport:transport.close()
        for task in list(tasks):task.cancel()
        await asyncio.gather(*tasks,return_exceptions=True)
        await tg.disconnect()
