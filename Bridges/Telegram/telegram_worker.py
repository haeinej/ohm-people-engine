"""Private stdin/stdout transport. No files, host session store or desktop server."""
import asyncio
import json
import sys
from telethon import errors
from telegram import client, authorize, output, scan, read_answer

async def run():
    req=await read_answer()
    if req.get("action")=="stream":
        from telegram_live import live
        return await live(req)
    if req.get("action")=="probe":
        return {"state":"ready"}
    if req.get("action")=="perform":
        operation=req["operation"]
        if not isinstance(operation.get("target"),str) or not operation["target"]:
            raise ValueError()
        field="send" if operation["kind"]=="send" else "operation"
        if field=="operation" and operation["kind"] not in {
            "reply","react","edit","delete","forward","download","upload","recent",
            "read","pin","unpin","pinChat","unpinChat","archiveChat","restoreChat","mute","unmute"
        }:
            raise ValueError()
        return await scan({"session":req["session"],field:operation})
    if req.get("action")=="sync":
        return await scan({"session":req["session"],"known":req["known"],"refreshBefore":req["refreshBefore"]})
    if req.get("action")!="login":
        raise ValueError()
    session={"api_id":int(req["api_id"]),"api_hash":req["api_hash"]}
    tg=client(session,login=True)
    try:
        await asyncio.wait_for(tg.connect(),25)
        me=await authorize(tg)
        if not me or me.bot:
            raise ValueError()
        if req.get("owner") and req["owner"]!=str(me.id):
            await tg.log_out()
            return {"error":"account"}
        session.update(key=tg.session.save(),owner=str(me.id))
        return {"state":"saved","session":session,"owner":str(me.id)}
    finally:
        await tg.disconnect()

if __name__=="__main__":
    if sys.stdin.isatty() or sys.stdout.isatty():
        sys.exit("Use private pipes.")
    try:
        output(**asyncio.run(run()))
    except errors.FloodWaitError as exc:
        output(error="limited",seconds=exc.seconds)
    except (errors.UnauthorizedError,errors.AuthKeyError,errors.ApiIdInvalidError,errors.ApiIdPublishedFloodError):
        output(error="login")
    except Exception:
        output(error="offline")
