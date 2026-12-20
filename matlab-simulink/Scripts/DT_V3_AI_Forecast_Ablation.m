%% 0. Auto-locate project root (Mega Project) and add all subfolders
scriptDir = fileparts(mfilename('fullpath'));
if isempty(scriptDir)
    scriptDir = pwd;
end
[~, curName] = fileparts(scriptDir);
if strcmpi(curName, 'scripts')
    projRoot = fileparts(scriptDir);
else
    projRoot = scriptDir;
end
addpath(genpath(projRoot));

%% 1. Load Digital Twin dataset
csvPath = which('DT_V3_AI_Dataset.csv');
assert(~isempty(csvPath), 'DT_V3_AI_Dataset.csv not found anywhere inside %s', projRoot);
T = readtable(csvPath);
T = sortrows(T, 'Timestamp');

%% 1. Load Digital Twin dataset
T = readtable('DT_V3_AI_Dataset.csv');
T = sortrows(T, 'Timestamp');

%% 2. Exact-timestamp alignment (prevents leaking across multi-day gaps)
[h15, i15] = ismember(T.Timestamp - minutes(15), T.Timestamp);
[h30, i30] = ismember(T.Timestamp - minutes(30), T.Timestamp);
[h45, i45] = ismember(T.Timestamp - minutes(45), T.Timestamp);
[h60, i60] = ismember(T.Timestamp - minutes(60), T.Timestamp);
[hf60, if60] = ismember(T.Timestamp + minutes(60), T.Timestamp);

valid = h15 & h30 & h45 & h60 & hf60;
T_cur = T(valid, :);

% Target: Measured Oil Temperature 60 minutes ahead
y_fut = T.OTI_meas(if60(valid));

%% 3. Feature Engineering (Temporal + Rolling Trends)
hr = hour(T_cur.Timestamp) + minute(T_cur.Timestamp)/60;
sin_hr = sin(2*pi*hr/24);
cos_hr = cos(2*pi*hr/24);

dKVA_15m = T_cur.KVA - T.KVA(i15(valid));
dOTI_15m = T_cur.OTI_meas - T.OTI_meas(i15(valid));

KVA_1h_avg = (T_cur.KVA + T.KVA(i15(valid)) + T.KVA(i30(valid)) + ...
              T.KVA(i45(valid)) + T.KVA(i60(valid))) / 5;
OTI_1h_avg = (T_cur.OTI_meas + T.OTI_meas(i15(valid)) + T.OTI_meas(i30(valid)) + ...
              T.OTI_meas(i45(valid)) + T.OTI_meas(i60(valid))) / 5;

% Feature Set A: Raw IoT Sensors Only
X_raw = [T_cur.KVA, T_cur.ATI, T_cur.OTI_meas, ...
         dKVA_15m, dOTI_15m, KVA_1h_avg, OTI_1h_avg, sin_hr, cos_hr];
names_raw = {'KVA','ATI','OTI_meas','dKVA_15m','dOTI_15m', ...
             'KVA_1h_avg','OTI_1h_avg','sin_hr','cos_hr'};

% Feature Set B: Raw Sensors + Physics-Based Digital Twin Outputs
X_twin = [X_raw, T_cur.P_cu_W, T_cur.T_oil_pred, T_cur.T_wdg_est, T_cur.Residual_T];
names_twin = [names_raw, {'P_cu_W','T_oil_pred','T_wdg_est','Residual_T'}];

%% 4. Strict Chronological 70% Train / 30% Test Split
N = height(T_cur);
sp = floor(0.70 * N);

y_tr = y_fut(1:sp);          y_te = y_fut(sp+1:end);
t_te = T_cur.Timestamp(sp+1:end);

%% 5. Train Boosted Regression Trees (LSBoost) for Both Feature Sets
rng(42); % Reproducible results
tSpec = templateTree('MinLeafSize', 15, 'MaxNumSplits', 20);

mRaw  = fitrensemble(X_raw(1:sp,:),  y_tr, 'Method', 'LSBoost', ...
    'NumLearningCycles', 100, 'LearnRate', 0.08, 'Learners', tSpec, ...
    'PredictorNames', names_raw);

mTwin = fitrensemble(X_twin(1:sp,:), y_tr, 'Method', 'LSBoost', ...
    'NumLearningCycles', 100, 'LearnRate', 0.08, 'Learners', tSpec, ...
    'PredictorNames', names_twin);

%% 6. Evaluate on Unseen Test Split
yp_pers = T_cur.OTI_meas(sp+1:end);          % Persistence: OTI(t+60) = OTI(t)
yp_raw  = predict(mRaw,  X_raw(sp+1:end,:));
yp_twin = predict(mTwin, X_twin(sp+1:end,:));

calc_metrics = @(yt, yp) [ ...
    sqrt(mean((yt - yp).^2)), ...
    mean(abs(yt - yp)), ...
    1 - sum((yt - yp).^2) / sum((yt - mean(yt)).^2) ];

M = [calc_metrics(y_te, yp_pers);
     calc_metrics(y_te, yp_raw);
     calc_metrics(y_te, yp_twin)];

Ablation_Results = table( ...
    ["Persistence_Baseline"; "AI_Raw_Sensors_Only"; "AI_Digital_Twin_Enhanced"], ...
    M(:,1), M(:,2), M(:,3), ...
    'VariableNames', {'Model','Test_RMSE_C','Test_MAE_C','Test_R2'});

fprintf('\n=== 60-MIN AHEAD OIL TEMP FORECASTING (N_train=%d, N_test=%d) ===\n', sp, numel(y_te));
disp(Ablation_Results);

%% 7. Save Best Forecast Model & Plot Diagnostics
artDir = fullfile(projRoot, 'artifacts');
if ~isfolder(artDir)
    artDir = fullfile(projRoot, 'Artifacts');
end
if ~isfolder(artDir)
    artDir = projRoot;
end
save(fullfile(artDir, 'DT_V3_ForecastModels.mat'), 'mRaw', 'mTwin', 'Ablation_Results', 'names_twin');

figure('Name', '60-Min Oil Temp Forecast & Feature Importance', 'Color', 'w');

% Panel 1: 5-day unseen test slice
N_show = min(480, numel(y_te));
subplot(2,1,1);
plot(t_te(1:N_show), y_te(1:N_show), 'k', 'LineWidth', 1.2); hold on;
plot(t_te(1:N_show), yp_raw(1:N_show), '--', 'LineWidth', 1);
plot(t_te(1:N_show), yp_twin(1:N_show), 'LineWidth', 1.2);
ylabel('OTI at t+60m (°C)');
legend('Actual OTI', 'Raw Sensors AI', 'Digital Twin AI');
title('Unseen Test Set: 60-Minute-Ahead Oil Temperature Forecast');
grid on;

% Panel 2: Feature Importance (Digital Twin Model)
subplot(2,1,2);
imp = predictorImportance(mTwin);
[imp_sorted, idx] = sort(imp, 'descend');
bar(imp_sorted);
xticks(1:numel(names_twin));
xticklabels(names_twin(idx));
xtickangle(30);
ylabel('Importance');
title('Feature Importance (Digital Twin Forecast Model)');
grid on;