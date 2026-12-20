%% 0. Auto-locate project root and add subfolders
scriptDir = fileparts(mfilename('fullpath'));
if isempty(scriptDir), scriptDir = pwd; end
[~, curName] = fileparts(scriptDir);
if strcmpi(curName, 'scripts')
    projRoot = fileparts(scriptDir);
else
    projRoot = scriptDir;
end
addpath(genpath(projRoot));

%% 1. Load locked thermal parameters & cleaned dataset
DT_V3_Thermal_Parameters;
csvPath = which('DT_V3_AI_Dataset.csv');
assert(~isempty(csvPath), 'DT_V3_AI_Dataset.csv not found inside %s', projRoot);
T = sortrows(readtable(csvPath), 'Timestamp');

% Keep contiguous 15-min steps for clean physics simulation
dt_min = [15; minutes(diff(T.Timestamp))];
T = T(dt_min == 15, :);
N = height(T);
sp = floor(0.70 * N); % Strict chronological 70/30 split BEFORE fault injection

%% 2. Generate 4 physical operating regimes (Train & Test separately)
rng(42);
[Xraw_tr, Xtwin_tr, y_tr] = build_fault_scenarios(T(1:sp, :), S_rated, P_cu_rated, P_core_rated, R_oa, C_o, R_wo, C_w);
[Xraw_te, Xtwin_te, y_te] = build_fault_scenarios(T(sp+1:end, :), S_rated, P_cu_rated, P_core_rated, R_oa, C_o, R_wo, C_w);

names_raw  = {'KVA','ATI','OTI_meas','dOTI_15m'};
names_twin = {'KVA','ATI','OTI_meas','dOTI_15m','Loading_pct','T_oil_pred','T_wdg_est','Residual_T'};

%% 3. Train Random Forest Classifiers (Raw Sensors vs. Digital Twin)
mFaultRaw  = fitcensemble(Xraw_tr,  y_tr, 'Method', 'Bag', 'NumLearningCycles', 60, 'PredictorNames', names_raw);
mFaultTwin = fitcensemble(Xtwin_tr, y_tr, 'Method', 'Bag', 'NumLearningCycles', 60, 'PredictorNames', names_twin);

%% 4. Evaluate on Unseen Test Timeline
yp_raw  = predict(mFaultRaw,  Xraw_te);
yp_twin = predict(mFaultTwin, Xtwin_te);

[acc_r, f1_r] = eval_multiclass(y_te, yp_raw);
[acc_t, f1_t] = eval_multiclass(y_te, yp_twin);

Fault_Ablation = table( ...
    ["Fault_AI_Raw_Sensors"; "Fault_AI_Digital_Twin"], ...
    [acc_r; acc_t], [f1_r; f1_t], ...
    'VariableNames', {'Model','Test_Accuracy_pct','Test_Macro_F1_pct'});

fprintf('\n=== FAULT CLASSIFICATION ABLATION (UNSEEN TEST TIMELINE) ===\n');
disp(Fault_Ablation);

%% 5. Save to Artifacts & Plot Side-by-Side Confusion Matrices
artDir = fullfile(projRoot, 'Artifacts');
if ~isfolder(artDir), artDir = fullfile(projRoot, 'artifacts'); end
if ~isfolder(artDir), artDir = projRoot; end
save(fullfile(artDir, 'DT_V3_FaultModels.mat'), 'mFaultRaw', 'mFaultTwin', 'Fault_Ablation');

figure('Name', 'Fault Classification: Raw Sensors vs Digital Twin', 'Color', 'w');
subplot(1,2,1);
confusionchart(y_te, yp_raw);
title(sprintf('Raw Sensors Only (Macro F1: %.1f%%)', f1_r));

subplot(1,2,2);
confusionchart(y_te, yp_twin);
title(sprintf('Digital Twin Enhanced (Macro F1: %.1f%%)', f1_t));

%% --- Local Helper Functions ---
function [Xraw, Xtwin, Y] = build_fault_scenarios(D, S_rated, P_cu_rated, P_core_rated, R_oa, C_o, R_wo, C_w)
    M = height(D);
    dt = repmat(900, M-1, 1); % 15-min steps [s]
    P_core = repmat(P_core_rated, M, 1);
    noise = @() 1.2 * randn(M, 1); % Realistic sensor/model noise

    % Scenario 1: Healthy (real field data)
    KVA_1 = D.KVA;  OTI_1 = D.OTI_meas;
    [To_1, Tw_1] = sim_two_node(R_oa, C_o, R_wo, C_w, dt, P_cu_rated*((KVA_1*1000)/S_rated).^2, P_core, D.ATI, OTI_1(1));

    % Scenario 2: Sustained Overload (1.45x load, healthy cooling)
    KVA_2 = D.KVA * 1.45;
    [To_2, Tw_2] = sim_two_node(R_oa, C_o, R_wo, C_w, dt, P_cu_rated*((KVA_2*1000)/S_rated).^2, P_core, D.ATI, D.OTI_meas(1));
    OTI_2 = To_2 + noise(); % Measured OTI follows overloaded physics

    % Scenario 3: Cooling Degradation (normal load, R_oa degraded 2.2x)
    KVA_3 = D.KVA;
    [To_3_actual, ~] = sim_two_node(R_oa*2.2, C_o, R_wo, C_w, dt, P_cu_rated*((KVA_3*1000)/S_rated).^2, P_core, D.ATI, D.OTI_meas(1));
    OTI_3 = To_3_actual + noise();
    To_3 = To_1; Tw_3 = Tw_1; % Healthy twin still predicts normal OTI!

    % Scenario 4: OTI Sensor Drift (normal load, +8 C sensor bias)
    KVA_4 = D.KVA;
    OTI_4 = D.OTI_meas + 8.0 + 0.5*randn(M,1);
    To_4 = To_1; Tw_4 = Tw_1; % Healthy twin predicts normal OTI

    % Stack features
    pack = @(kva, ati, oti, to, tw) deal( ...
        [kva, ati, oti, [0; diff(oti)]], ...
        [kva, ati, oti, [0; diff(oti)], (kva*1000/S_rated)*100, to, tw, oti - to]);

    [r1, t1] = pack(KVA_1, D.ATI, OTI_1, To_1, Tw_1);
    [r2, t2] = pack(KVA_2, D.ATI, OTI_2, To_2, Tw_2);
    [r3, t3] = pack(KVA_3, D.ATI, OTI_3, To_3, Tw_3);
    [r4, t4] = pack(KVA_4, D.ATI, OTI_4, To_4, Tw_4);

    Xraw  = [r1; r2; r3; r4];
    Xtwin = [t1; t2; t3; t4];
    Y = categorical([repmat("Healthy", M, 1); repmat("Overload", M, 1); ...
                     repmat("Cooling_Degradation", M, 1); repmat("Sensor_Drift", M, 1)]);
end

function [acc, macroF1] = eval_multiclass(yt, yp)
    acc = mean(yt == yp) * 100;
    cls = categories(yt);
    f1s = zeros(numel(cls), 1);
    for i = 1:numel(cls)
        tp = sum(yp == cls{i} & yt == cls{i});
        fp = sum(yp == cls{i} & yt ~= cls{i});
        fn = sum(yp ~= cls{i} & yt == cls{i});
        f1s(i) = 2*tp / max(2*tp + fp + fn, 1);
    end
    macroF1 = mean(f1s) * 100;
end

function [To, Tw] = sim_two_node(R_oa, C_o, R_wo, C_w, dt, P_cu, P_core, T_amb, T_init)
    M = length(P_cu);
    To = zeros(M, 1); Tw = zeros(M, 1);
    To(1) = T_init;   Tw(1) = T_init + 5;
    inv_Rwo = 1 / R_wo; inv_Roa = 1 / R_oa;
    for k = 2:M
        h = max(dt(k-1), 1);
        a11 = C_w/h + inv_Rwo; a12 = -inv_Rwo;
        a21 = -inv_Rwo;        a22 = C_o/h + inv_Rwo + inv_Roa;
        b1  = (C_w/h)*Tw(k-1) + P_cu(k);
        b2  = (C_o/h)*To(k-1) + P_core(k) + T_amb(k)*inv_Roa;
        detA = a11*a22 - a12*a21;
        Tw(k) = (a22*b1 - a12*b2) / detA;
        To(k) = (a11*b2 - a21*b1) / detA;
    end
end