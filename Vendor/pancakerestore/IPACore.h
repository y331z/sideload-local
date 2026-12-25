#ifndef IPACORE_H
#define IPACORE_H

char *PRInit(const char *config);

long long PRNewOperation(void);

char *PRCall(long long operation, const char *method, const char *arguments);

char *PRProgress(long long operation);

void PRCancel(long long operation);

char *PRLogs(long long afterSequence);

void PRFree(char *pointer);

#endif
