// Foreground state only, no fixture, compilation, temperature overrides or lease.
ObjC.import("Foundation")
function run() {
    const p=$.NSProcessInfo.processInfo
    const read=()=>({at:new Date().toISOString(),state:Number(p.thermalState),lowPower:Boolean(p.isLowPowerModeEnabled)})
    // Apple requires a read of thermalState before registration (NSProcessInfo.h).
    const probes=[read()]
    const changes=[]
    const start=Date.now()
    const center=$.NSNotificationCenter.defaultCenter
    const notification=$.NSProcessInfoThermalStateDidChangeNotification
    const observer=center.addObserverForNameObjectQueueUsingBlock(notification,null,$.NSOperationQueue.mainQueue, function(note) {
        changes.push(read())
    })
    let next=start+60000
    while (Number(p.thermalState)!==0 && probes.length<11) {
        const left=next-Date.now()
        if(left>0) {
            if (!$.NSRunLoop.currentRunLoop.runModeBeforeDate($.NSDefaultRunLoopMode,$.NSDate.dateWithTimeIntervalSinceNow(left/1000))) throw Error("native run loop ended early")
        }
        if(Date.now()>=next) {
            probes.push(read())
            next+=60000
        }
    }
    const end=read()
    center.removeObserver(observer)
    return JSON.stringify({probes,changes,end,elapsedMS:Date.now()-start})
}
