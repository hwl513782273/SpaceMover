export namespace main {
	
	export class Account {
	    id: string;
	    maskedID: string;
	    nickname: string;
	    sessionCount: number;
	    lastActivity: string;
	    isCurrent: boolean;
	
	    static createFrom(source: any = {}) {
	        return new Account(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.id = source["id"];
	        this.maskedID = source["maskedID"];
	        this.nickname = source["nickname"];
	        this.sessionCount = source["sessionCount"];
	        this.lastActivity = source["lastActivity"];
	        this.isCurrent = source["isCurrent"];
	    }
	}
	export class CreditResource {
	    id: string;
	    packageCode: string;
	    packageName: string;
	    total: number;
	    remaining: number;
	    used: number;
	    expireAtMS: number;
	    summaryOnly: boolean;
	
	    static createFrom(source: any = {}) {
	        return new CreditResource(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.id = source["id"];
	        this.packageCode = source["packageCode"];
	        this.packageName = source["packageName"];
	        this.total = source["total"];
	        this.remaining = source["remaining"];
	        this.used = source["used"];
	        this.expireAtMS = source["expireAtMS"];
	        this.summaryOnly = source["summaryOnly"];
	    }
	}
	export class AccountCredit {
	    userID: string;
	    nickname: string;
	    totalCapacity: number;
	    totalRemaining: number;
	    expiringSoonRemaining: number;
	    expiredRemaining: number;
	    soonestExpireAtMS: number;
	    resources: CreditResource[];
	    error: string;
	    updatedAtMS: number;
	
	    static createFrom(source: any = {}) {
	        return new AccountCredit(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.userID = source["userID"];
	        this.nickname = source["nickname"];
	        this.totalCapacity = source["totalCapacity"];
	        this.totalRemaining = source["totalRemaining"];
	        this.expiringSoonRemaining = source["expiringSoonRemaining"];
	        this.expiredRemaining = source["expiredRemaining"];
	        this.soonestExpireAtMS = source["soonestExpireAtMS"];
	        this.resources = this.convertValues(source["resources"], CreditResource);
	        this.error = source["error"];
	        this.updatedAtMS = source["updatedAtMS"];
	    }
	
		convertValues(a: any, classs: any, asMap: boolean = false): any {
		    if (!a) {
		        return a;
		    }
		    if (a.slice && a.map) {
		        return (a as any[]).map(elem => this.convertValues(elem, classs));
		    } else if ("object" === typeof a) {
		        if (asMap) {
		            for (const key of Object.keys(a)) {
		                a[key] = new classs(a[key]);
		            }
		            return a;
		        }
		        return new classs(a);
		    }
		    return a;
		}
	}
	export class BenefitAutoConfig {
	    autoCheckin: boolean;
	    autoTravel: boolean;
	    autoRefreshCredits: boolean;
	    refreshIntervalMinutes: number;
	    dailyHour: number;
	    lastCheckinDay: string;
	    lastTravelDay: string;
	
	    static createFrom(source: any = {}) {
	        return new BenefitAutoConfig(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.autoCheckin = source["autoCheckin"];
	        this.autoTravel = source["autoTravel"];
	        this.autoRefreshCredits = source["autoRefreshCredits"];
	        this.refreshIntervalMinutes = source["refreshIntervalMinutes"];
	        this.dailyHour = source["dailyHour"];
	        this.lastCheckinDay = source["lastCheckinDay"];
	        this.lastTravelDay = source["lastTravelDay"];
	    }
	}
	export class BenefitRunResult {
	    note: string;
	    problem: string;
	    details: string[];
	
	    static createFrom(source: any = {}) {
	        return new BenefitRunResult(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.note = source["note"];
	        this.problem = source["problem"];
	        this.details = source["details"];
	    }
	}
	export class TravelLogEntry {
	    accountID: string;
	    accountName: string;
	    action: string;
	    state: string;
	    rewardCredit: number;
	    claimed: boolean;
	    skip: string;
	    message: string;
	    atMS: number;
	
	    static createFrom(source: any = {}) {
	        return new TravelLogEntry(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.accountID = source["accountID"];
	        this.accountName = source["accountName"];
	        this.action = source["action"];
	        this.state = source["state"];
	        this.rewardCredit = source["rewardCredit"];
	        this.claimed = source["claimed"];
	        this.skip = source["skip"];
	        this.message = source["message"];
	        this.atMS = source["atMS"];
	    }
	}
	export class CheckinOutcome {
	    accountID: string;
	    accountName: string;
	    result: string;
	    message: string;
	    atMS: number;
	
	    static createFrom(source: any = {}) {
	        return new CheckinOutcome(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.accountID = source["accountID"];
	        this.accountName = source["accountName"];
	        this.result = source["result"];
	        this.message = source["message"];
	        this.atMS = source["atMS"];
	    }
	}
	export class CreditSummary {
	    totalRemaining: number;
	    accountCount: number;
	    missingCount: number;
	    failedCount: number;
	    soonestAccountID: string;
	    soonestAccountName: string;
	    soonestExpireAtMS: number;
	    soonestRemaining: number;
	    soonestPackName: string;
	
	    static createFrom(source: any = {}) {
	        return new CreditSummary(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.totalRemaining = source["totalRemaining"];
	        this.accountCount = source["accountCount"];
	        this.missingCount = source["missingCount"];
	        this.failedCount = source["failedCount"];
	        this.soonestAccountID = source["soonestAccountID"];
	        this.soonestAccountName = source["soonestAccountName"];
	        this.soonestExpireAtMS = source["soonestExpireAtMS"];
	        this.soonestRemaining = source["soonestRemaining"];
	        this.soonestPackName = source["soonestPackName"];
	    }
	}
	export class BenefitState {
	    config: BenefitAutoConfig;
	    credits: Record<string, AccountCredit>;
	    summary: CreditSummary;
	    checkinLogs: CheckinOutcome[];
	    travelLogs: TravelLogEntry[];
	    lastRefreshMS: number;
	    credentialUIDs: string[];
	    accountUIDs: string[];
	    accountNames: Record<string, string>;
	    busy: boolean;
	    busyText: string;
	
	    static createFrom(source: any = {}) {
	        return new BenefitState(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.config = this.convertValues(source["config"], BenefitAutoConfig);
	        this.credits = this.convertValues(source["credits"], AccountCredit, true);
	        this.summary = this.convertValues(source["summary"], CreditSummary);
	        this.checkinLogs = this.convertValues(source["checkinLogs"], CheckinOutcome);
	        this.travelLogs = this.convertValues(source["travelLogs"], TravelLogEntry);
	        this.lastRefreshMS = source["lastRefreshMS"];
	        this.credentialUIDs = source["credentialUIDs"];
	        this.accountUIDs = source["accountUIDs"];
	        this.accountNames = source["accountNames"];
	        this.busy = source["busy"];
	        this.busyText = source["busyText"];
	    }
	
		convertValues(a: any, classs: any, asMap: boolean = false): any {
		    if (!a) {
		        return a;
		    }
		    if (a.slice && a.map) {
		        return (a as any[]).map(elem => this.convertValues(elem, classs));
		    } else if ("object" === typeof a) {
		        if (asMap) {
		            for (const key of Object.keys(a)) {
		                a[key] = new classs(a[key]);
		            }
		            return a;
		        }
		        return new classs(a);
		    }
		    return a;
		}
	}
	
	
	
	export class Environment {
	    platform: string;
	    workBuddyRoot: string;
	    databasePath: string;
	    projectsPath: string;
	    databaseExists: boolean;
	    authFile: string;
	    currentUID: string;
	    currentName: string;
	    authTried: string[];
	
	    static createFrom(source: any = {}) {
	        return new Environment(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.platform = source["platform"];
	        this.workBuddyRoot = source["workBuddyRoot"];
	        this.databasePath = source["databasePath"];
	        this.projectsPath = source["projectsPath"];
	        this.databaseExists = source["databaseExists"];
	        this.authFile = source["authFile"];
	        this.currentUID = source["currentUID"];
	        this.currentName = source["currentName"];
	        this.authTried = source["authTried"];
	    }
	}
	export class Session {
	    id: string;
	    title: string;
	    userID: string;
	    cwd: string;
	    status: string;
	    model: string;
	    createdAt: string;
	    updatedAt: string;
	    deleted: boolean;
	
	    static createFrom(source: any = {}) {
	        return new Session(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.id = source["id"];
	        this.title = source["title"];
	        this.userID = source["userID"];
	        this.cwd = source["cwd"];
	        this.status = source["status"];
	        this.model = source["model"];
	        this.createdAt = source["createdAt"];
	        this.updatedAt = source["updatedAt"];
	        this.deleted = source["deleted"];
	    }
	}
	export class SwitchIdentityInfo {
	    userID: string;
	    nickname: string;
	    sourceLabel: string;
	    filePath: string;
	    modifiedAt: string;
	    tokenExpiry: string;
	    modifiedMS: number;
	    hasToken: boolean;
	
	    static createFrom(source: any = {}) {
	        return new SwitchIdentityInfo(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.userID = source["userID"];
	        this.nickname = source["nickname"];
	        this.sourceLabel = source["sourceLabel"];
	        this.filePath = source["filePath"];
	        this.modifiedAt = source["modifiedAt"];
	        this.tokenExpiry = source["tokenExpiry"];
	        this.modifiedMS = source["modifiedMS"];
	        this.hasToken = source["hasToken"];
	    }
	}
	export class SwitchResult {
	    switchedTo: string;
	    migrated: number;
	    authBackupPath: string;
	    dbBackupPath: string;
	    relaunched: boolean;
	    warnings: string[];
	
	    static createFrom(source: any = {}) {
	        return new SwitchResult(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.switchedTo = source["switchedTo"];
	        this.migrated = source["migrated"];
	        this.authBackupPath = source["authBackupPath"];
	        this.dbBackupPath = source["dbBackupPath"];
	        this.relaunched = source["relaunched"];
	        this.warnings = source["warnings"];
	    }
	}
	export class TransferExecuteResult {
	    insertedRows: number;
	    replacedRows: number;
	    keptLocalRows: number;
	    messagesCopied: number;
	    messagesKeptLocal: number;
	    messagesBackedUp: number;
	    unmappedCount: number;
	    skippedByUser: number;
	    backupPath: string;
	    warnings: string[];
	
	    static createFrom(source: any = {}) {
	        return new TransferExecuteResult(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.insertedRows = source["insertedRows"];
	        this.replacedRows = source["replacedRows"];
	        this.keptLocalRows = source["keptLocalRows"];
	        this.messagesCopied = source["messagesCopied"];
	        this.messagesKeptLocal = source["messagesKeptLocal"];
	        this.messagesBackedUp = source["messagesBackedUp"];
	        this.unmappedCount = source["unmappedCount"];
	        this.skippedByUser = source["skippedByUser"];
	        this.backupPath = source["backupPath"];
	        this.warnings = source["warnings"];
	    }
	}
	export class TransferExportResult {
	    path: string;
	    count: number;
	
	    static createFrom(source: any = {}) {
	        return new TransferExportResult(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.path = source["path"];
	        this.count = source["count"];
	    }
	}
	export class TransferPreviewItem {
	    id: string;
	    title: string;
	    cwd: string;
	    kind: string;
	    incomingUpdatedAt: string;
	    localUpdatedAt: string;
	    localTitle: string;
	    suggestUseIncoming: boolean;
	    hasMessages: boolean;
	    messagesBytes: number;
	
	    static createFrom(source: any = {}) {
	        return new TransferPreviewItem(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.id = source["id"];
	        this.title = source["title"];
	        this.cwd = source["cwd"];
	        this.kind = source["kind"];
	        this.incomingUpdatedAt = source["incomingUpdatedAt"];
	        this.localUpdatedAt = source["localUpdatedAt"];
	        this.localTitle = source["localTitle"];
	        this.suggestUseIncoming = source["suggestUseIncoming"];
	        this.hasMessages = source["hasMessages"];
	        this.messagesBytes = source["messagesBytes"];
	    }
	}
	export class TransferPreviewResult {
	    items: TransferPreviewItem[];
	    sourceCwds: string[];
	    suggestedMapping: Record<string, string>;
	    newCount: number;
	    conflictCount: number;
	    autoGuessed: number;
	    exportedAt: string;
	    platform: string;
	    appVersion: string;
	
	    static createFrom(source: any = {}) {
	        return new TransferPreviewResult(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.items = this.convertValues(source["items"], TransferPreviewItem);
	        this.sourceCwds = source["sourceCwds"];
	        this.suggestedMapping = source["suggestedMapping"];
	        this.newCount = source["newCount"];
	        this.conflictCount = source["conflictCount"];
	        this.autoGuessed = source["autoGuessed"];
	        this.exportedAt = source["exportedAt"];
	        this.platform = source["platform"];
	        this.appVersion = source["appVersion"];
	    }
	
		convertValues(a: any, classs: any, asMap: boolean = false): any {
		    if (!a) {
		        return a;
		    }
		    if (a.slice && a.map) {
		        return (a as any[]).map(elem => this.convertValues(elem, classs));
		    } else if ("object" === typeof a) {
		        if (asMap) {
		            for (const key of Object.keys(a)) {
		                a[key] = new classs(a[key]);
		            }
		            return a;
		        }
		        return new classs(a);
		    }
		    return a;
		}
	}
	
	export class UsageDay {
	    key: string;
	    requests: number;
	    input: number;
	    output: number;
	    cacheRead: number;
	    total: number;
	    credit: number;
	
	    static createFrom(source: any = {}) {
	        return new UsageDay(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.key = source["key"];
	        this.requests = source["requests"];
	        this.input = source["input"];
	        this.output = source["output"];
	        this.cacheRead = source["cacheRead"];
	        this.total = source["total"];
	        this.credit = source["credit"];
	    }
	}
	export class UsageModelDay {
	    model: string;
	    days: Record<string, Array<number>>;
	
	    static createFrom(source: any = {}) {
	        return new UsageModelDay(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.model = source["model"];
	        this.days = source["days"];
	    }
	}
	export class UsageModelRow {
	    name: string;
	    requests: number;
	    tokens: number;
	    credit: number;
	    fraction: number;
	
	    static createFrom(source: any = {}) {
	        return new UsageModelRow(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.name = source["name"];
	        this.requests = source["requests"];
	        this.tokens = source["tokens"];
	        this.credit = source["credit"];
	        this.fraction = source["fraction"];
	    }
	}
	export class UsageResult {
	    generatedAt: string;
	    platform: string;
	    fileCount: number;
	    hitCount: number;
	    reusedFiles: number;
	    days: UsageDay[];
	    models: UsageModelRow[];
	    modelDays: UsageModelDay[];
	    totalTokens: number;
	    totalCredit: number;
	    totalRequests: number;
	    cacheHitRate: number;
	
	    static createFrom(source: any = {}) {
	        return new UsageResult(source);
	    }
	
	    constructor(source: any = {}) {
	        if ('string' === typeof source) source = JSON.parse(source);
	        this.generatedAt = source["generatedAt"];
	        this.platform = source["platform"];
	        this.fileCount = source["fileCount"];
	        this.hitCount = source["hitCount"];
	        this.reusedFiles = source["reusedFiles"];
	        this.days = this.convertValues(source["days"], UsageDay);
	        this.models = this.convertValues(source["models"], UsageModelRow);
	        this.modelDays = this.convertValues(source["modelDays"], UsageModelDay);
	        this.totalTokens = source["totalTokens"];
	        this.totalCredit = source["totalCredit"];
	        this.totalRequests = source["totalRequests"];
	        this.cacheHitRate = source["cacheHitRate"];
	    }
	
		convertValues(a: any, classs: any, asMap: boolean = false): any {
		    if (!a) {
		        return a;
		    }
		    if (a.slice && a.map) {
		        return (a as any[]).map(elem => this.convertValues(elem, classs));
		    } else if ("object" === typeof a) {
		        if (asMap) {
		            for (const key of Object.keys(a)) {
		                a[key] = new classs(a[key]);
		            }
		            return a;
		        }
		        return new classs(a);
		    }
		    return a;
		}
	}

}

