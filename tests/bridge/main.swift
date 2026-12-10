import Foundation

signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IOLBF, 0)
print("== 上りの関門")
runFilterTests()
print("== 中継")
runRelayTests()
finishTests()
