%% 1. Load Digital Twin labeled dataset
T = readtable('DT_V3_AI_Dataset.csv');
T = sortrows(T, 'Timestamp');

isAbn = string(T.Condition) ~= "Normal";   % 1 = High_Load / Overload / Thermal_Anomaly

%% 2. Build 15-min rate-of-change features & 60-min ahead predictive target
% Exact timestamp matching avoids predicting across multi-day data gaps
[hasPrev, idxPrev] = ismember(T.Timestamp - minutes(15), T.Timestamp);
[hasFut,  idxFut]  = ismember(T.Timestamp + minutes(60), T.Timestamp);

valid = hasPrev & hasFut;
T_cur = T(valid, :);
dKVA  = T_cur.KVA      - T.KVA(idxPrev(valid));
dOTI  = T_cur.OTI_meas - T.OTI_meas(idxPrev(valid));
y_fut = double(isAbn(idxFut(valid)));      % Target: Abnormal 60 min from now

X = [T_cur.KVA, T_cur.ATI, T_cur.OTI_meas, T_cur.T_oil_pred, ...
    T_cur.T_wdg_est, T_cur.Residual_T, dKVA, dOTI];
featNames = {'KVA','ATI','OTI_meas','T_oil_pred','T_wdg_est','Residual_T','dKVA_15m','dOTI_15m'};

%% 3. Strict chronological 70% Train / 30% Test split (no shuffling)
N = size(X, 1);
splitIdx = floor(0.70 * N);

X_tr = X(1:splitIdx, :);      y_tr = y_fut(1:splitIdx);
X_te = X(splitIdx+1:end, :);  y_te = y_fut(splitIdx+1:end);

fprintf('Predictive samples: %d (Train: %d, Test: %d | Test Abnormal: %d)\n', ...
    N, numel(y_tr), numel(y_te), sum(y_te));

%% 4. Train 3 candidate classifiers (handling class imbalance)
% Model 1: Cost-sensitive Decision Tree
mTree = fitctree(X_tr, y_tr, 'PredictorNames', featNames, ...
    'Cost', [0 1; 5 0], 'MinLeafSize', 10);

% Model 2: Random Forest (Bagged Trees with misclassification cost)
mRF = fitcensemble(X_tr, y_tr, 'Method', 'Bag', 'NumLearningCycles', 50, ...
    'PredictorNames', featNames, 'Cost', [0 1; 5 0]);

% Model 3: RUSBoost (specifically designed for imbalanced classes)
mRUS = fitcensemble(X_tr, y_tr, 'Method', 'RUSBoost', 'NumLearningCycles', 60, ...
    'LearnRate', 0.1, 'PredictorNames', featNames);

%% 5. Evaluate all 3 models on unseen Test split
models = {mTree, mRF, mRUS};
names  = ["Decision_Tree"; "Random_Forest"; "RUSBoost"];
Acc = zeros(3,1); Prec = zeros(3,1); Rec = zeros(3,1); F1 = zeros(3,1);
preds = cell(3,1);

for k = 1:3
    yp = predict(models{k}, X_te);
    preds{k} = yp;
    TP = sum(yp == 1 & y_te == 1);
    FP = sum(yp == 1 & y_te == 0);
    FN = sum(yp == 0 & y_te == 1);
    TN = sum(yp == 0 & y_te == 0);

    Acc(k)  = (TP + TN) / numel(y_te) * 100;
    Prec(k) = TP / max(TP + FP, 1) * 100;
    Rec(k)  = TP / max(TP + FN, 1) * 100;
    F1(k)   = 2 * Prec(k) * Rec(k) / max(Prec(k) + Rec(k), 1e-6);
end

Results = table(names, Acc, Prec, Rec, F1, ...
    'VariableNames', {'Model','Accuracy_pct','Precision_pct','Recall_pct','F1_Score'});
disp('=== 60-MIN AHEAD ABNORMALITY PREDICTION (UNSEEN TEST SET) ===');
disp(Results);

%% 6. Save best model (by F1) & plot Confusion Matrix
[~, bestIdx] = max(F1);
BestModel = models{bestIdx};
BestModelName = names(bestIdx);
save('DT_V3_BestModel.mat', 'BestModel', 'BestModelName', 'featNames', 'Results');

figure('Name', 'AI/ML Evaluation', 'Color', 'w');
confusionchart(categorical(y_te, [0 1], {'Normal','Abnormal'}), ...
    categorical(preds{bestIdx}, [0 1], {'Normal','Abnormal'}));
title("60-Min Early Warning — Best Model: " + strrep(BestModelName, '_', ' '));